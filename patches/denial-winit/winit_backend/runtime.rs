//! Nested Wayland/Winit runtime loop for Denial (Zygone host backend).

use std::collections::BTreeSet;
use std::error::Error;
use std::fs::OpenOptions;
use std::io;
use std::os::fd::OwnedFd;
use std::path::Path;
use std::sync::{Arc, Mutex, mpsc};
use std::time::{Duration, Instant};

use ::winit::event_loop::pump_events::PumpStatus;
use calloop::signals::{Signal, Signals};
use denial_core::topology::{PixelSize, TopologyManager};
use denial_flutter_engine::RenderOperationResult;
use smithay::backend::drm::DrmDeviceFd;
use smithay::backend::renderer::gles::GlesRenderer;
use smithay::backend::winit::{self, WinitEvent};
use smithay::reexports::calloop::EventLoop;
use smithay::reexports::calloop::channel::Event as ChannelEvent;
use smithay::utils::{DeviceFd, Physical, Size};
use tracing::{error, info, warn};

use super::present::{Presenter, wait_fence};
use super::topology::{
    DEFAULT_REFRESH_MILLIHZ, GL_TEXTURE_SLOTS, OUTPUT_ID, OUTPUT_NAME, WinitOutputPlan,
    scale_factor_to_120,
};
use crate::flutter_launcher::{FlutterLaunchConfiguration, FlutterLauncher};
use crate::flutter_runtime::{OutputGeometryTransition, SampledBufferHoldBatch};
use crate::frame_request::{FrameTick, OutputFrameRequest};
use crate::lifecycle::ShutdownReason;
use crate::native_shortcut::ShortcutManager;
use crate::options::{Options, RuntimeLimit};
use crate::output_control::{ControlEvent, OutputControlFailure, OutputControlServer};
use crate::portal_ipc::{PortalCommand, PortalIpcServer};
use crate::runtime_state::RuntimeState;
use crate::wayland_frontend::{FrontendConfig, WaylandFrontend};
use crate::*;

const REPLACEMENT_DEADLINE: Duration = Duration::from_secs(5);
const REPLACEMENT_RETRY_DELAY: Duration = Duration::from_millis(16);
const SAMPLED_FENCE_DEADLINE: Duration = Duration::from_secs(5);
const MAX_LOOP_SLEEP: Duration = Duration::from_millis(8);

struct SampledReleases {
    pending: Vec<(OwnedFd, SampledBufferHoldBatch, Instant)>,
}

impl SampledReleases {
    fn new() -> Self {
        Self {
            pending: Vec::new(),
        }
    }

    fn drain(&mut self, events: &mut RuntimeState, now: Instant) -> io::Result<()> {
        for (fence, batch) in events.sampled_buffer_releases.drain(..) {
            if let Some(fence) = fence {
                self.pending.push((fence, batch, now));
            }
        }
        let mut index = 0;
        while index < self.pending.len() {
            if wait_fence(Some(&self.pending[index].0), 0)? {
                self.pending.swap_remove(index);
            } else if now.saturating_duration_since(self.pending[index].2) >= SAMPLED_FENCE_DEADLINE
            {
                return Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    "sampled Wayland buffer fence timed out on Winit backend",
                ));
            } else {
                index += 1;
            }
        }
        Ok(())
    }
}

struct PendingResizeReplacement {
    target_size: PixelSize,
    target_scale_120: u32,
    staged_plan: Option<WinitOutputPlan>,
    started: Instant,
    retry_at: Instant,
    receiver: Option<mpsc::Receiver<RenderOperationResult>>,
}

fn open_optional_render_device(explicit: Option<&Path>) -> Option<DrmDeviceFd> {
    let candidate = explicit.unwrap_or_else(|| Path::new("/dev/dri/renderD128"));
    match OpenOptions::new().read(true).write(true).open(candidate) {
        Ok(file) => {
            let owned_fd: OwnedFd = file.into();
            info!(
                path = %candidate.display(),
                "opened optional DRM render device for Winit backend"
            );
            Some(DrmDeviceFd::new(DeviceFd::from(owned_fd)))
        }
        Err(error) => {
            if explicit.is_some() {
                warn!(
                    path = %candidate.display(),
                    %error,
                    "explicit --render-device unavailable; continuing without DRM syncobj"
                );
            } else {
                info!(
                    path = %candidate.display(),
                    %error,
                    "no DRM render node available; continuing without DRM syncobj"
                );
            }
            None
        }
    }
}

fn reject_unsupported_control_requests(events: &mut RuntimeState) {
    for request in events.control.output_applies.drain(..) {
        request.reply(Err(OutputControlFailure::new(
            "unsupported",
            "Winit output geometry is owned by the host window",
        )));
    }
    for request in events.control.output_confirmations.drain(..) {
        request.reply(Err(OutputControlFailure::new(
            "unsupported",
            "Winit output geometry is owned by the host window",
        )));
    }
}

pub(crate) fn run(options: Options) -> Result<(), Box<dyn Error>> {
    let bundle = options
        .flutter_bundle
        .as_deref()
        .ok_or("Winit backend requires --flutter-bundle")?;
    let limit = options.runtime_limit();

    // Connect to the host Wayland compositor (e.g. Zygone) before creating our
    // own Wayland listener or modifying WAYLAND_DISPLAY in child environments.
    let (mut backend, mut winit_events) = winit::init::<GlesRenderer>()?;
    backend.window().set_title("Denial");
    // Denial composites the guest cursor, including client-provided shapes.
    backend.window().set_cursor_visible(false);

    let initial_window = backend.window_size();
    let initial_size = PixelSize::new(
        u32::try_from(initial_window.w.max(1))?,
        u32::try_from(initial_window.h.max(1))?,
    );
    let configured_scale_override = options.scales_120.get(OUTPUT_NAME).copied();
    let initial_scale_120 =
        configured_scale_override.unwrap_or_else(|| scale_factor_to_120(backend.scale_factor()));
    let initial_refresh = options
        .refresh_millihz
        .get(OUTPUT_NAME)
        .copied()
        .unwrap_or(DEFAULT_REFRESH_MILLIHZ);

    let signals = Signals::new(&[
        Signal::SIGINT,
        Signal::SIGTERM,
        Signal::SIGUSR1,
        Signal::SIGUSR2,
    ])?;
    let mut event_loop: EventLoop<'static, RuntimeState> = EventLoop::try_new()?;
    event_loop
        .handle()
        .insert_source(signals, |event, _, state| match event.signal() {
            Signal::SIGINT => state.lifecycle.request_shutdown(ShutdownReason::Interrupt),
            Signal::SIGTERM => state.lifecycle.request_shutdown(ShutdownReason::Terminate),
            Signal::SIGUSR1 => state.flutter_reload_requested = true,
            Signal::SIGUSR2 => {
                warn!("Winit geometry is owned by the host window; KMS reconfiguration ignored")
            }
            _ => {}
        })?;

    let mut settings = settings::SettingsManager::load()?;
    if let Err(error) = settings.keyboard().compiled_layout_names() {
        warn!(
            %error,
            path = %settings.path().display(),
            "configured keyboard is unavailable; using the safe US keymap without overwriting the file"
        );
        settings.replace_invalid_keyboard_with_default();
    }
    let shortcuts = ShortcutManager::load()?;

    let (portal_commands, portal_command_source) =
        smithay::reexports::calloop::channel::channel::<PortalCommand>();
    event_loop.handle().insert_source(
        portal_command_source,
        |event, _, state: &mut RuntimeState| {
            if let ChannelEvent::Msg(command) = event {
                match command {
                    PortalCommand::Eis(command) => {
                        if state.wayland.is_some() {
                            wayland_frontend::eis_command(state, command);
                        }
                    }
                    PortalCommand::Inhibit { inhibits } => state.set_portal_inhibits(inhibits),
                    PortalCommand::UserActivity => state.note_portal_user_activity(),
                }
            }
        },
    )?;
    let portal = PortalIpcServer::start(settings.theme_snapshot(), portal_commands)?;

    let mut topology = TopologyManager::default();
    let mut plan = WinitOutputPlan::prepare(
        &topology,
        initial_size,
        initial_scale_120,
        initial_refresh,
        1,
    )?;
    topology = plan.topology.clone();

    let (control, control_source) = OutputControlServer::start(
        plan.output_control_state(),
        settings.revision(),
        settings.document_json()?,
    )?;
    event_loop.handle().insert_source(
        control_source,
        |event, _, state: &mut RuntimeState| {
            if let ChannelEvent::Msg(request) = event {
                match request {
                    ControlEvent::OutputApply(request) => {
                        state.control.output_applies.push_back(request);
                    }
                    ControlEvent::OutputConfirmation(request) => {
                        state.control.output_confirmations.push_back(request);
                    }
                    ControlEvent::Settings(request) => {
                        state.control.settings.push_back(request);
                    }
                    ControlEvent::SystemControl(request) => {
                        state.control.system.push_back(request);
                    }
                    ControlEvent::UiDevelopment(request) => {
                        request.reply(Err(OutputControlFailure::new(
                            "unsupported",
                            "Winit UI development control is not wired",
                        )));
                    }
                    ControlEvent::SoftwareDimming(request) => {
                        let (_, reply) = request.into_parts();
                        let _ = reply.send(Err(OutputControlFailure::new(
                            "unsupported",
                            "Winit software dimming is not wired",
                        )));
                    }
                    event @ (ControlEvent::Shell(_)
                    | ControlEvent::RecordShortcut(_)
                    | ControlEvent::Windows(_)
                    | ControlEvent::OpenColorTuning
                    | ControlEvent::ReopenColorTuning) => state.receive_control(event),
                    ControlEvent::SaveColor(change) => {
                        if state.wayland.is_some() {
                            state.receive_control(ControlEvent::SaveColor(change));
                        }
                    }
                    ControlEvent::RepaintApp(app_id) => state.control.repaint_apps.push(app_id),
                    ControlEvent::ReapplyGamma
                    | ControlEvent::RefreshHold { .. }
                    | ControlEvent::RepaintOutputs
                    | ControlEvent::RebuildOutputs => {}
                }
            }
        },
    )?;
    let publisher = control.publisher();
    let runtime_events_tx = flutter_desktop::install_runtime_events(&mut event_loop)?;

    let optional_render_fd = open_optional_render_device(options.render_device.as_deref());
    let mut frontend = WaylandFrontend::new(
        &mut event_loop,
        &plan.snapshot,
        None,
        "winit",
        None,
        optional_render_fd,
        FrontendConfig {
            xwayland_enabled: options.xwayland,
            work_area: options.work_area.clone(),
            scrolling_layout_axes: options.scrolling_layout_axes.clone(),
            settings,
            shortcuts,
        },
    )?;
    frontend.defer_implicit_dmabuf_wait = true;
    frontend.init_renderer(backend.renderer())?;
    let wayland_socket = frontend.socket_name().to_os_string();
    let x11_display = frontend.xdisplay_name();
    info!(
        wayland_display = ?wayland_socket,
        x11_display = ?x11_display,
        width = plan.size.width,
        height = plan.size.height,
        scale_120 = plan.scale_120,
        "Denial Winit backend Wayland frontend listening"
    );

    let mut launcher = FlutterLauncher::new(
        FlutterLaunchConfiguration {
            bundle,
            offscreen_blit: false,
            debug_bundle: options.flutter_debug_bundle.clone(),
            ui_workspace: options.flutter_ui_workspace.clone(),
        },
        runtime_events_tx,
        Some(wayland_socket),
        x11_display,
        Some(control.socket_path_os_string()),
        options.work_area.clone(),
        options.start_locked,
    )?;

    let initial_pool = plan.target_pool(GL_TEXTURE_SLOTS);
    let prepared = launcher.prepare_with_pools(
        backend.renderer().egl_context(),
        [initial_pool.clone()],
        plan.atlas.pixel_size,
    )?;
    let mut runtime = launcher.start_with_pools(
        backend.renderer().egl_context(),
        [initial_pool],
        &plan.snapshot,
        &plan.atlas,
        plan.refresh_millihz,
        Some(prepared),
    )?;
    runtime.enable_native_frame_clock();

    let mut events = flutter_desktop::initialize(
        &mut event_loop,
        &runtime,
        Some(frontend),
        plan.atlas.pixel_size,
        Arc::new(Mutex::new(gamma_control::GammaController::default())),
        Some(publisher.clone()),
        Some(portal.publisher()),
    )?;
    events.replacement_flutter_rehydration_pending = true;
    events.install_workspace_snapshot(&mut runtime)?;
    runtime.begin_scene_recovery(Instant::now())?;

    let mut desktop = flutter_desktop::Startup::new(
        limit,
        options.polkit_agent,
        std::env::var("DENIAL_WINIT_DESKTOP").ok().as_deref() != Some("0"),
    );
    let mut presenter = Presenter::new();
    let mut sampled = SampledReleases::new();
    let mut pending_textures = BTreeSet::<i64>::new();
    let mut pending_resize: Option<(Size<i32, Physical>, f64)> = None;
    let mut resize_replacement: Option<PendingResizeReplacement> = None;
    let mut redraw_needed = true;
    let mut in_flight_render = false;
    let mut next_slot = 0usize;
    let mut tick_serial = 0u64;
    let mut render_serial = 0u64;
    let mut frames = 0u64;
    let started = Instant::now();
    let mut next_tick = started;
    let mut recovery_expiry_logged = false;

    let loop_result: Result<(), Box<dyn Error>> = (|| {
        loop {
            let mut flush_clients = false;
            let status = winit_events.dispatch_new_events(|event| match event {
                WinitEvent::Input(input_event) => {
                    flush_clients |= wayland_frontend::process_winit_input_event(
                        &mut events,
                        input_event,
                        || backend.window_size(),
                    );
                }
                WinitEvent::Resized { size, scale_factor } => {
                    pending_resize = Some((size, scale_factor));
                    redraw_needed = true;
                }
                WinitEvent::Focus(false) => {
                    wayland_frontend::reset_all_input_devices(&mut events);
                    flush_clients = true;
                }
                WinitEvent::Focus(true) => {
                    redraw_needed = true;
                }
                WinitEvent::CloseRequested => {
                    events
                        .lifecycle
                        .request_shutdown(ShutdownReason::Terminate);
                }
                WinitEvent::Redraw => {
                    redraw_needed = true;
                }
            });
            if !matches!(status, PumpStatus::Continue) {
                events
                    .lifecycle
                    .request_shutdown(ShutdownReason::Terminate);
            }

            if flush_clients && let Some(frontend) = events.wayland.as_mut() {
                frontend.display_handle.flush_clients()?;
            }

            let now = Instant::now();
            let timeout = if !events.flutter_events.is_empty()
                || events.flutter_input.has_pending()
                || pending_resize.is_some()
                || resize_replacement.is_some()
                || (redraw_needed && !in_flight_render && now >= next_tick)
            {
                Duration::ZERO
            } else {
                runtime
                    .next_dispatch_timeout(now)
                    .min(next_tick.saturating_duration_since(now))
                    .min(MAX_LOOP_SLEEP)
            };
            if let Some(frontend) = events.wayland.as_mut() {
                frontend.display_handle.flush_clients()?;
            }
            event_loop.dispatch(timeout, &mut events)?;

            let now = Instant::now();
            sampled.drain(&mut events, now)?;
            if let Some(frontend) = events.wayland.as_mut() {
                frontend.reap_capture_source_reads();
            }

            flutter_desktop::process_flutter_event_batch(&mut runtime, &mut events)?;
            sampled.drain(&mut events, now)?;
            if runtime.take_logout_requested() {
                events
                    .lifecycle
                    .request_shutdown(ShutdownReason::Logout);
            }

            if events.lifecycle.shutdown_reason().is_some()
                || matches!(limit, RuntimeLimit::Duration(d) if now.duration_since(started) >= d)
                || matches!(limit, RuntimeLimit::Frames(n) if frames >= n)
            {
                break;
            }

            reject_unsupported_control_requests(&mut events);
            for app_id in std::mem::take(&mut events.control.repaint_apps) {
                pending_textures.extend(runtime.app_texture_ids(&app_id));
            }
            synchronize_authentication_boundary(&mut events);
            if let Some(frontend) = events.wayland.as_mut() {
                frontend.process_pending_dmabufs(backend.renderer())?;
            }
            flutter_settings_sync::synchronize_system_bar_configuration(
                &mut runtime,
                &mut events,
                Some(&mut launcher),
            );
            flutter_desktop::synchronize_periodic_shell_services(&mut runtime, &mut events)?;
            synchronize_flutter_window_management(&mut runtime, &mut events)?;
            synchronize_flutter_scene(&publisher, &mut runtime, &mut events)?;
            synchronize_flutter_input_layout(&mut runtime, &mut events)?;
            synchronize_wayland_cursor(&mut runtime, &mut events)?;

            let scene_ready = !events.replacement_flutter_rehydration_pending
                && events.scene_sync.pending_metadata_revision().is_none()
                && events.pending_shell_actions.is_empty()
                && events.window_events.pending.is_empty();
            runtime.synchronize_scene_recovery(
                events.scene_sync.metadata_revision(),
                scene_ready,
            )?;

            // Handle resize / scale-factor changes from the host window.
            if let Some((size, scale_factor)) = pending_resize {
                if size.w > 0 && size.h > 0 {
                    let target_size = PixelSize::new(size.w as u32, size.h as u32);
                    let target_scale_120 = configured_scale_override
                        .unwrap_or_else(|| scale_factor_to_120(scale_factor));
                    if target_size == plan.size && target_scale_120 == plan.scale_120 {
                        pending_resize = None;
                    } else if target_size == plan.size && resize_replacement.is_none() {
                        if !runtime.external_work_pending(OUTPUT_ID, now) {
                            let next_plan = plan.with_scale(target_scale_120)?;
                            runtime.reconfigure_output_geometry(
                                &next_plan.snapshot,
                                &next_plan.atlas,
                                OutputGeometryTransition::Immediate,
                            )?;
                            if let Some(frontend) = events.wayland.as_mut() {
                                frontend.update_topology(&next_plan.snapshot)?;
                            }
                            events.flutter_input.resize(next_plan.atlas.pixel_size);
                            events.synchronize_flutter_pointer_position();
                            events.install_workspace_snapshot(&mut runtime)?;
                            events.scene_sync.mark_dirty();
                            plan = next_plan;
                            topology = plan.topology.clone();
                            publisher.publish(plan.output_control_state());
                            pending_resize = None;
                            redraw_needed = true;
                        }
                    } else if let Some(replacement) = resize_replacement.as_mut() {
                        replacement.target_size = target_size;
                        replacement.target_scale_120 = target_scale_120;
                        pending_resize = None;
                    } else {
                        runtime.revoke_external_targets();
                        resize_replacement = Some(PendingResizeReplacement {
                            target_size,
                            target_scale_120,
                            staged_plan: None,
                            started: now,
                            retry_at: now,
                            receiver: None,
                        });
                        pending_resize = None;
                    }
                } else {
                    pending_resize = None;
                }
            }

            if let Some(mut replacement) = resize_replacement.take() {
                // Drain any ready frame from the previous pool so the broker
                // reaches the retired state before replacing the GL pool.
                while let Some(frame) = runtime.take_ready_frame(|o| o == OUTPUT_ID) {
                    in_flight_render = false;
                    let _ = runtime.publish_output(&frame);
                    let _ = runtime.release_output(OUTPUT_ID, frame.index);
                }
                if now.saturating_duration_since(replacement.started) >= REPLACEMENT_DEADLINE {
                    return Err("Winit GL pool replacement timed out".into());
                }
                if let Some(receiver) = replacement.receiver.as_ref() {
                    match receiver.try_recv() {
                        Ok(RenderOperationResult::Completed) => {
                            let next_plan = replacement
                                .staged_plan
                                .take()
                                .expect("staged plan present during pool replacement");
                            presenter.clear_cache();
                            runtime.finish_external_pool_replacement(
                                &next_plan.snapshot,
                                &next_plan.atlas,
                                next_plan.refresh_millihz,
                            )?;
                            if let Some(frontend) = events.wayland.as_mut() {
                                frontend.update_topology(&next_plan.snapshot)?;
                            }
                            events.flutter_input.resize(next_plan.atlas.pixel_size);
                            events.synchronize_flutter_pointer_position();
                            events.install_workspace_snapshot(&mut runtime)?;
                            events.scene_sync.mark_dirty();
                            runtime.begin_scene_recovery(now)?;
                            recovery_expiry_logged = false;
                            plan = next_plan;
                            topology = plan.topology.clone();
                            publisher.publish(plan.output_control_state());
                            next_slot = 0;
                            in_flight_render = false;
                            redraw_needed = true;
                            info!(
                                width = plan.size.width,
                                height = plan.size.height,
                                scale_120 = plan.scale_120,
                                generation = plan.pool_generation,
                                "Winit GL output pool resized on retained Flutter engine"
                            );
                            // If another resize arrived while this swap ran, queue it.
                            if replacement.target_size != plan.size
                                || replacement.target_scale_120 != plan.scale_120
                            {
                                pending_resize = Some((
                                    (
                                        replacement.target_size.width as i32,
                                        replacement.target_size.height as i32,
                                    )
                                        .into(),
                                    f64::from(replacement.target_scale_120) / 120.0,
                                ));
                            }
                        }
                        Ok(RenderOperationResult::Busy) => {
                            replacement.receiver = None;
                            replacement.retry_at = now + REPLACEMENT_RETRY_DELAY;
                            resize_replacement = Some(replacement);
                        }
                        Ok(RenderOperationResult::Rejected) => {
                            return Err("Winit GL pool replacement was rejected".into());
                        }
                        Ok(RenderOperationResult::Uncertain)
                        | Err(mpsc::TryRecvError::Disconnected) => {
                            return Err("Winit GL pool replacement lost raster thread proof".into());
                        }
                        Err(mpsc::TryRecvError::Empty) => {
                            resize_replacement = Some(replacement);
                        }
                    }
                } else if now >= replacement.retry_at
                    && !runtime.external_retirement_pending(OUTPUT_ID, now)
                    && sampled.pending.is_empty()
                {
                    let next_plan = WinitOutputPlan::prepare(
                        &topology,
                        replacement.target_size,
                        replacement.target_scale_120,
                        plan.refresh_millihz,
                        plan.pool_generation.saturating_add(1),
                    )?;
                    let receiver = runtime.begin_external_gl_pool_replacement(
                        next_plan.external_pool_descriptor(),
                        GL_TEXTURE_SLOTS,
                    )?;
                    replacement.staged_plan = Some(next_plan);
                    replacement.receiver = Some(receiver);
                    resize_replacement = Some(replacement);
                } else {
                    resize_replacement = Some(replacement);
                }
                continue;
            }

            // Deliver any completed Flutter frame to the Winit surface.
            if let Some(frame) = runtime.take_ready_frame(|o| o == OUTPUT_ID) {
                in_flight_render = false;
                runtime.publish_output(&frame)?;
                let recovery_expired = runtime.scene_recovery_expired(now);
                if recovery_expired && !recovery_expiry_logged {
                    warn!("Winit scene recovery barrier timed out; presenting frames directly");
                    recovery_expiry_logged = true;
                }
                let allowed = runtime.scene_recovery_frame_allowed(&frame) || recovery_expired;
                if allowed {
                    if let Some(frontend) = events.wayland.as_mut() {
                        frontend.external_frame_submitted(OUTPUT_ID, frame.request.tick.sequence);
                    }
                    let presented =
                        presenter.present_frame(&mut backend, &runtime, &frame, plan.size)?;
                    runtime.release_output(OUTPUT_ID, frame.index)?;
                    if let Some(frontend) = events.wayland.as_mut() {
                        frontend.external_frame_completed(
                            OUTPUT_ID,
                            frame.request.tick.sequence,
                            presented,
                        );
                        if presented {
                            let presented_at = Instant::now();
                            frontend.external_frame_presented(
                                OUTPUT_ID,
                                &frame.feedback,
                                presented_at,
                            )?;
                            frontend.screencopy_output_presented(OUTPUT_ID, frame.capture_revision);
                        }
                    }
                    if presented {
                        runtime.scene_recovery_frame_accepted(frame.request);
                        frames += 1;
                        redraw_needed = false;
                        if let Some(frontend) = events.wayland.as_ref() {
                            desktop.activate(
                                true,
                                &runtime,
                                frontend,
                                Some(control.socket_path()),
                                &launcher,
                            );
                        }
                    }
                } else {
                    runtime.release_output(OUTPUT_ID, frame.index)?;
                    redraw_needed = true;
                }
            }

            if in_flight_render && !runtime.external_work_pending(OUTPUT_ID, now) {
                in_flight_render = false;
            }

            let updates = runtime.take_output_updates();
            for (_, textures) in &updates {
                pending_textures.extend(textures.iter().copied());
            }
            runtime.recycle_output_updates(updates);

            let interval =
                Duration::from_nanos(1_000_000_000_000 / u64::from(plan.refresh_millihz));
            if now >= next_tick {
                let elapsed = now.duration_since(next_tick).as_nanos();
                let period = interval.as_nanos().max(1);
                let periods = u64::try_from(elapsed / period).unwrap_or(0).saturating_add(1);
                let remainder = Duration::from_nanos((elapsed % period) as u64);
                let render_deadline = now.checked_sub(remainder).unwrap_or(now);
                let presentation_target = render_deadline + interval;
                tick_serial = tick_serial.saturating_add(periods);
                next_tick = presentation_target;

                let tick = FrameTick {
                    output: OUTPUT_ID,
                    sequence: tick_serial,
                    nominal_interval: interval,
                    effective_interval: interval,
                    interval,
                    render_deadline,
                    presentation_target,
                };
                if let Some(frontend) = events.wayland.as_mut() {
                    frontend.frame_tick(tick, None, false)?;
                }

                let wants_frame = redraw_needed
                    || !pending_textures.is_empty()
                    || runtime.has_pending_vsync()
                    || runtime.wants_output_ticks()
                    || frames == 0;
                if !in_flight_render && wants_frame {
                    let slot = next_slot % GL_TEXTURE_SLOTS;
                    if runtime.select_external_target(
                        OUTPUT_ID,
                        plan.pool_generation,
                        slot,
                        GL_TEXTURE_SLOTS,
                    ) {
                        next_slot = (slot + 1) % GL_TEXTURE_SLOTS;
                        render_serial = render_serial.saturating_add(1);
                        let request = OutputFrameRequest {
                            tick,
                            dirty_serial: render_serial,
                            lock_frame_token: 0,
                            fingerprint_epoch: 0,
                            scene_recovery_token: 0,
                            cursor: Default::default(),
                            must_present: true,
                        };
                        let flutter_output = runtime.with_frame_readiness(|pending, _| {
                            pending.flutter_requested.then_some(OUTPUT_ID)
                        });
                        let texture_ids: Vec<i64> =
                            std::mem::take(&mut pending_textures).into_iter().collect();
                        let dispatch = runtime.render_authorized_output_status(
                            request,
                            texture_ids.iter().copied(),
                            flutter_output,
                        )?;
                        if dispatch.authorized {
                            in_flight_render = true;
                        } else {
                            runtime.revoke_external_targets();
                            pending_textures.extend(texture_ids);
                        }
                    }
                }
            }
        }
        Ok(())
    })();

    desktop.stop();
    runtime.revoke_external_targets();
    while let Some(frame) = runtime.take_ready_frame(|o| o == OUTPUT_ID) {
        let _ = runtime.publish_output(&frame);
        let _ = runtime.release_output(OUTPUT_ID, frame.index);
    }
    presenter.clear_cache();
    if let Err(error) = runtime.shutdown() {
        error!(%error, "Flutter runtime shutdown failed on Winit backend");
        std::mem::forget(sampled);
        std::mem::forget(events);
        std::mem::forget(event_loop);
        std::mem::forget(backend);
        return Err(format!("Flutter shutdown failed on Winit backend: {error}").into());
    }
    drop(sampled);
    drop(events);
    drop(event_loop);
    drop(backend);
    loop_result
}
