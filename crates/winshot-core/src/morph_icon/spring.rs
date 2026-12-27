use crate::{Error, Result};

#[derive(Clone, Copy, Debug)]
pub struct Spring {
    pub stiffness: f32,
    pub damping: f32,
}

impl Default for Spring {
    fn default() -> Self {
        Self {
            stiffness: 380.0,
            damping: 28.0,
        }
    }
}

#[derive(Clone, Copy, Debug, Default)]
pub struct SpringState {
    pub position: f32,
    pub velocity: f32,
}

impl SpringState {
    pub fn is_settled(self, target: f32) -> bool {
        (target - self.position).abs() < 0.001 && self.velocity.abs() < 0.001
    }
}

impl Spring {
    /// Advance a unit-mass spring. Time is in seconds and damping may be zero.
    /// On settling, snap the last subpixel error to the exact target.
    pub fn step(self, state: &mut SpringState, target: f32, dt_seconds: f32) -> Result<bool> {
        if ![
            state.position,
            state.velocity,
            target,
            dt_seconds,
            self.stiffness,
            self.damping,
        ]
        .iter()
        .all(|value| value.is_finite())
            || dt_seconds < 0.0
            || self.stiffness <= 0.0
            || self.damping < 0.0
        {
            return Err(Error::InvalidInput);
        }
        if dt_seconds > 0.0 && !state.is_settled(target) {
            let steps = (f64::from(dt_seconds) * 240.0).ceil().clamp(1.0, 256.0) as usize;
            let dt = f64::from(dt_seconds) / steps as f64;
            let force = dt * f64::from(self.stiffness) * 0.5;
            let divisor = 1.0 + dt * (f64::from(self.damping) + force) * 0.5;
            let mut x = f64::from(state.position) - f64::from(target);
            let mut v = f64::from(state.velocity);
            // Implicit midpoint does not gain energy even when a long display
            // pause requires a larger step than the normal 240 Hz interval.
            for _ in 0..steps {
                let mid_v = (v - force * x) / divisor;
                x += dt * mid_v;
                v = 2.0 * mid_v - v;
            }
            let position = (x + f64::from(target)) as f32;
            let velocity = v as f32;
            if !position.is_finite() || !velocity.is_finite() {
                return Err(Error::InvalidInput);
            }
            *state = SpringState { position, velocity };
        }
        let settled = state.is_settled(target);
        if settled {
            *state = SpringState {
                position: target,
                velocity: 0.0,
            };
        }
        Ok(settled)
    }
}
