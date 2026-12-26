//! Presenting Flutter's GL texture targets onto the nested Winit window surface.

use std::error::Error;
use std::io;
use std::mem::ManuallyDrop;
use std::os::fd::{AsRawFd, OwnedFd};

use denial_core::topology::PixelSize;
use smithay::backend::renderer::gles::{GlesRenderer, GlesTexture, ffi as gl};
use smithay::backend::renderer::{Frame, Renderer};
use smithay::backend::winit::WinitGraphicsBackend;
use smithay::utils::{Buffer as BufferCoord, Rectangle, Size, Transform};
use tracing::warn;

use super::topology::OUTPUT_ID;
use crate::flutter_runtime::{FlutterRuntime, ReadyOutputFrame};

/// Maximum time to wait for Flutter's raster fence before blitting.
const FRAME_FENCE_WAIT_MS: i32 = 50;

pub(crate) fn wait_fence(fence: Option<&OwnedFd>, timeout_ms: i32) -> io::Result<bool> {
    let Some(fd) = fence else {
        return Ok(true);
    };
    let mut pollfd = libc::pollfd {
        fd: fd.as_raw_fd(),
        events: libc::POLLIN,
        revents: 0,
    };
    loop {
        // SAFETY: `pollfd` points to one initialized `libc::pollfd` whose `fd`
        // is borrowed from a live `OwnedFd` for the duration of this call.
        let rc = unsafe { libc::poll(&mut pollfd, 1, timeout_ms) };
        if rc < 0 {
            let error = io::Error::last_os_error();
            if error.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            return Err(error);
        }
        if rc == 0 {
            return Ok(false);
        }
        if pollfd.revents & (libc::POLLERR | libc::POLLNVAL) != 0 {
            return Err(io::Error::other("Flutter frame fence reported poll error"));
        }
        return Ok((pollfd.revents & libc::POLLIN) != 0);
    }
}

/// Caches borrowed `GlesTexture` wrappers around `FlutterGlHandler`-owned
/// `scanout_texture` IDs without transferring GL texture ownership to Smithay.
#[derive(Default)]
pub(crate) struct Presenter {
    textures: Vec<((u32, Size<i32, BufferCoord>), ManuallyDrop<GlesTexture>)>,
}

impl Presenter {
    pub fn new() -> Self {
        Self::default()
    }

    /// Drops cached wrappers without running `GlesTexture::drop`, which would
    /// otherwise queue `glDeleteTextures` on textures owned by `FlutterGlHandler`.
    pub fn clear_cache(&mut self) {
        self.textures.clear();
    }

    fn borrowed_texture(
        &mut self,
        renderer: &GlesRenderer,
        tex_id: u32,
        size: Size<i32, BufferCoord>,
    ) -> &GlesTexture {
        let key = (tex_id, size);
        if let Some(index) = self.textures.iter().position(|(cached, _)| *cached == key) {
            return &self.textures[index].1;
        }
        // SAFETY: `tex_id` is a live `GL_TEXTURE_2D` allocated by
        // `FlutterGlHandler` in the same EGL share group as `renderer`, with
        // `GL_RGBA8` storage matching `size`. Wrapping it in `ManuallyDrop`
        // prevents Smithay from deleting Flutter's texture when evicted.
        let texture = ManuallyDrop::new(unsafe {
            GlesTexture::from_raw(renderer, Some(gl::RGBA8), true, tex_id, size)
        });
        self.textures.push((key, texture));
        &self.textures.last().expect("texture just cached").1
    }

    pub fn present_frame(
        &mut self,
        backend: &mut WinitGraphicsBackend<GlesRenderer>,
        runtime: &FlutterRuntime,
        frame: &ReadyOutputFrame,
        target_size: PixelSize,
    ) -> Result<bool, Box<dyn Error>> {
        let Some(tex_id) = runtime.external_target_texture(OUTPUT_ID, frame.index) else {
            warn!(
                slot = frame.index,
                "Winit presenter could not resolve Flutter GL target texture"
            );
            return Ok(false);
        };
        match wait_fence(frame.fence.as_ref(), FRAME_FENCE_WAIT_MS) {
            Ok(true) => {}
            Ok(false) => {
                warn!(
                    slot = frame.index,
                    timeout_ms = FRAME_FENCE_WAIT_MS,
                    "Flutter raster fence did not signal before Winit blit timeout"
                );
            }
            Err(error) => {
                warn!(%error, slot = frame.index, "error polling Flutter raster fence");
            }
        }
        let window_size = backend.window_size();
        if window_size.w <= 0 || window_size.h <= 0 {
            return Ok(false);
        }
        let tex_size: Size<i32, BufferCoord> = (
            i32::try_from(target_size.width)?,
            i32::try_from(target_size.height)?,
        )
            .into();
        let damage = Rectangle::from_size(window_size);
        {
            let (renderer, mut framebuffer) = backend.bind()?;
            let texture = self.borrowed_texture(renderer, tex_id, tex_size);
            let src = Rectangle::from_size((f64::from(tex_size.w), f64::from(tex_size.h)).into());
            let mut gles_frame =
                renderer.render(&mut framebuffer, window_size, Transform::Flipped180)?;
            gles_frame.render_texture_from_to(
                texture,
                src,
                damage,
                &[damage],
                &[damage],
                Transform::Normal,
                1.0,
                None,
                &[],
            )?;
            let _sync_point = gles_frame.finish()?;
        }
        backend.submit(Some(&[damage]))?;
        Ok(true)
    }
}
