//! Single-output topology management for the nested Winit backend.

use std::io;

use denial_core::topology::{
    AtlasPlan, LogicalPoint, OutputId, OutputSpec, OutputTransform, PixelSize, RenderViewId,
    SCALE_BASE, TopologyChange, TopologyManager, TopologySnapshot,
};

use crate::flutter_runtime::{ExternalPoolDescriptor, OutputRenderTargetPool, PoolSelection};
use crate::output_control::{
    OutputControlCapabilities, OutputControlMode, OutputControlOutput, OutputControlState,
    OutputTransformName,
};

pub(crate) const OUTPUT_ID: OutputId = OutputId(1);
pub(crate) const OUTPUT_NAME: &str = "Winit-1";
pub(crate) const DEFAULT_REFRESH_MILLIHZ: u32 = 60_000;
pub(crate) const GL_TEXTURE_SLOTS: usize = 3;

pub(crate) fn scale_factor_to_120(scale_factor: f64) -> u32 {
    if !scale_factor.is_finite() {
        return SCALE_BASE;
    }
    let clamped = scale_factor.clamp(0.25, 8.0);
    (clamped * f64::from(SCALE_BASE))
        .round()
        .clamp(f64::from(SCALE_BASE / 4), f64::from(SCALE_BASE * 8)) as u32
}

pub(crate) fn validate_scale(scale_120: u32) -> io::Result<()> {
    if !(SCALE_BASE / 4..=SCALE_BASE * 8).contains(&scale_120) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "Winit scale must be within [0.25, 8]",
        ));
    }
    Ok(())
}

#[derive(Clone)]
pub(crate) struct WinitOutputPlan {
    pub topology: TopologyManager,
    pub snapshot: TopologySnapshot,
    pub atlas: AtlasPlan,
    pub render_view_id: RenderViewId,
    pub configuration_generation: u64,
    pub pool_generation: u64,
    pub size: PixelSize,
    pub scale_120: u32,
    pub refresh_millihz: u32,
}

impl WinitOutputPlan {
    pub fn prepare(
        previous: &TopologyManager,
        size: PixelSize,
        scale_120: u32,
        refresh_millihz: u32,
        pool_generation: u64,
    ) -> io::Result<Self> {
        validate_scale(scale_120)?;
        if pool_generation == 0
            || size.width == 0
            || size.height == 0
            || size.width > i32::MAX as u32
            || size.height > i32::MAX as u32
            || refresh_millihz == 0
            || refresh_millihz > i32::MAX as u32
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                format!(
                    "invalid Winit output parameters: size={size:?}, refresh_millihz={refresh_millihz}, pool_generation={pool_generation}"
                ),
            ));
        }
        let mut topology = previous.clone();
        topology
            .apply([TopologyChange::Upsert(OutputSpec {
                id: OUTPUT_ID,
                name: OUTPUT_NAME.into(),
                position: LogicalPoint::new(0, 0),
                mode: size,
                scale_120,
                refresh_millihz,
                transform: OutputTransform::Normal,
            })])
            .map_err(io::Error::other)?;
        let snapshot = topology.snapshot();
        let atlas = AtlasPlan::for_snapshot(&snapshot)
            .ok_or_else(|| io::Error::other("Winit topology has no atlas"))?;
        let plans = atlas
            .render_outputs(&snapshot)
            .ok_or_else(|| io::Error::other("Winit topology has no native render plan"))?;
        let [plan] = plans.as_slice() else {
            return Err(io::Error::other("Winit requires one desktop render output"));
        };
        Ok(Self {
            topology,
            snapshot,
            atlas,
            render_view_id: plan.render_view_id,
            configuration_generation: plan.configuration_generation,
            pool_generation,
            size: plan.target_size,
            scale_120,
            refresh_millihz,
        })
    }

    pub fn with_scale(&self, scale_120: u32) -> io::Result<Self> {
        validate_scale(scale_120)?;
        let mut next = self.clone();
        let mut spec = next
            .snapshot
            .outputs
            .iter()
            .find(|output| output.id == OUTPUT_ID)
            .ok_or_else(|| io::Error::other("Winit output missing from topology"))?
            .clone();
        spec.scale_120 = scale_120;
        next.topology
            .apply([TopologyChange::Upsert(spec)])
            .map_err(io::Error::other)?;
        next.snapshot = next.topology.snapshot();
        next.atlas = AtlasPlan::for_snapshot(&next.snapshot)
            .ok_or_else(|| io::Error::other("invalid scaled Winit atlas"))?;
        if next.atlas.pixel_size != self.atlas.pixel_size {
            return Err(io::Error::other(
                "logical scale changed the physical Winit atlas",
            ));
        }
        next.scale_120 = scale_120;
        Ok(next)
    }

    pub fn target_pool(&self, slot_count: usize) -> OutputRenderTargetPool<'static> {
        OutputRenderTargetPool {
            output_id: OUTPUT_ID,
            render_view_id: self.render_view_id,
            configuration_generation: self.configuration_generation,
            size: self.size,
            selection: PoolSelection::External {
                generation: self.pool_generation,
                selected: None,
            },
            color: None,
            dmabufs: Vec::new(),
            overlays: Vec::new(),
            transfers: Vec::new(),
            gl_texture_slots: slot_count,
        }
    }

    pub fn external_pool_descriptor(&self) -> ExternalPoolDescriptor {
        ExternalPoolDescriptor {
            generation: self.pool_generation,
            configuration: self.configuration_generation,
            output: OUTPUT_ID,
            view: self.render_view_id,
            size: self.size,
            color: None,
        }
    }

    pub fn output_control_state(&self) -> OutputControlState {
        let spec = &self.snapshot.outputs[0];
        let rect = spec.logical_rect();
        let mode = OutputControlMode {
            width: self.size.width,
            height: self.size.height,
            refresh_millihz: self.refresh_millihz,
            preferred: true,
        };
        OutputControlState {
            capabilities: OutputControlCapabilities {
                apply: false,
                enable: false,
                position: false,
                mode: false,
                scale: false,
                transform: false,
                scrolling_layout_axis: false,
                adaptive_sync: false,
                dpms: false,
                mirror: false,
                ten_bit: false,
                persistent: false,
            },
            primary_output: Some(OUTPUT_NAME.into()),
            outputs: vec![OutputControlOutput {
                monitor_id: 1,
                name: OUTPUT_NAME.into(),
                description: "Winit nested display".into(),
                connected: true,
                enabled: true,
                powered: true,
                x: 0,
                y: 0,
                logical_width: rect.width.round().max(1.0) as u32,
                logical_height: rect.height.round().max(1.0) as u32,
                physical_width_mm: None,
                physical_height_mm: None,
                scale: f64::from(spec.scale_120) / f64::from(SCALE_BASE),
                transform: OutputTransformName::Normal,
                scrolling_layout_axis: Default::default(),
                adaptive_sync_supported: false,
                adaptive_sync: false,
                current_mode: Some(mode),
                modes: vec![mode],
            }],
            pending_confirmation: None,
        }
    }
}
