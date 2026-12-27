use super::{destination, handle, handle_mut, status};
use std::{
    ffi::{CStr, c_char},
    ptr,
};
use winshot_core::{
    Error, Result,
    morph_icon::{MAX_PATH_BYTES, MorphAnimation, MorphPlan, Spring, SpringState, StrokeFrame},
};

pub struct WinshotMorphPlan(MorphPlan);
pub struct WinshotMorphAnimation(MorphAnimation);

unsafe fn path<'a>(text: *const c_char) -> Result<&'a str> {
    if text.is_null() {
        return Err(Error::InvalidInput);
    }
    let bytes = unsafe { CStr::from_ptr(text) }.to_bytes();
    if bytes.len() > MAX_PATH_BYTES {
        return Err(Error::Limit);
    }
    std::str::from_utf8(bytes).map_err(|_| Error::InvalidData)
}

/// # Safety
/// Both path pointers must refer to readable NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_morph_plan_create(
    from_svg_utf8: *const c_char,
    to_svg_utf8: *const c_char,
    samples_per_stroke: u32,
) -> *mut WinshotMorphPlan {
    let create = || {
        MorphPlan::new(
            unsafe { path(from_svg_utf8)? },
            unsafe { path(to_svg_utf8)? },
            samples_per_stroke,
        )
    };
    create().map_or(ptr::null_mut(), |plan| {
        Box::into_raw(Box::new(WinshotMorphPlan(plan)))
    })
}

/// # Safety
/// A nonnull pointer must be a live handle returned by plan_create.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_morph_plan_destroy(plan: *mut WinshotMorphPlan) {
    if !plan.is_null() {
        drop(unsafe { Box::from_raw(plan) });
    }
}

/// # Safety
/// A nonnull pointer must be a live plan handle.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_morph_plan_stroke_count(plan: *const WinshotMorphPlan) -> u32 {
    unsafe { handle(plan) }.map_or(0, |plan| plan.0.stroke_count() as u32)
}

struct Output {
    points: *mut f32,
    points_cap: usize,
    counts: *mut u32,
    closed: *mut u8,
    alphas: *mut f32,
    stroke_cap: usize,
}

impl Output {
    unsafe fn write<'a>(
        self,
        samples: usize,
        frames: impl ExactSizeIterator<Item = StrokeFrame<'a>>,
    ) -> Result<()> {
        let strokes = frames.len();
        if self.points_cap > isize::MAX as usize / size_of::<f32>()
            || self.stroke_cap > isize::MAX as usize / size_of::<u32>()
            || self.points_cap < strokes * samples * 2
            || self.stroke_cap < strokes
        {
            return Err(Error::InvalidInput);
        }
        if strokes == 0 {
            return Ok(());
        }
        destination(self.points)?;
        destination(self.counts)?;
        destination(self.closed)?;
        destination(self.alphas)?;
        let mut xy = self.points;
        for (index, stroke) in frames.enumerate() {
            // Write into possibly uninitialized C buffer storage without forming references.
            unsafe {
                self.counts.add(index).write(samples as u32);
                self.closed.add(index).write(u8::from(stroke.closed));
                self.alphas.add(index).write(stroke.alpha);
                for [x, y] in stroke.points() {
                    xy.write(x);
                    xy.add(1).write(y);
                    xy = xy.add(2);
                }
            }
        }
        Ok(())
    }
}

/// # Safety
/// The plan must be live and all nonempty output buffers must be writable and disjoint.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_morph_plan_eval(
    plan: *const WinshotMorphPlan,
    progress: f32,
    out_points_xy_f32: *mut f32,
    out_points_cap: usize,
    out_stroke_counts: *mut u32,
    out_stroke_closed: *mut u8,
    out_stroke_alphas: *mut f32,
    out_stroke_cap: usize,
) -> i32 {
    status(|| {
        let plan = &unsafe { handle(plan)? }.0;
        let output = Output {
            points: out_points_xy_f32,
            points_cap: out_points_cap,
            counts: out_stroke_counts,
            closed: out_stroke_closed,
            alphas: out_stroke_alphas,
            stroke_cap: out_stroke_cap,
        };
        unsafe { output.write(plan.samples_per_stroke(), plan.frame(progress)?) }
    })
}

/// # Safety
/// Position and velocity must point to distinct initialized, writable floats.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_morph_spring_step(
    pos_ptr: *mut f32,
    vel_ptr: *mut f32,
    target: f32,
    dt_seconds: f32,
    stiffness: f32,
    damping: f32,
) -> i32 {
    if pos_ptr == vel_ptr || destination(pos_ptr).is_err() || destination(vel_ptr).is_err() {
        return -1;
    }
    let mut state = unsafe {
        SpringState {
            position: pos_ptr.read(),
            velocity: vel_ptr.read(),
        }
    };
    let Ok(settled) = (Spring { stiffness, damping }).step(&mut state, target, dt_seconds) else {
        return -1;
    };
    unsafe {
        pos_ptr.write(state.position);
        vel_ptr.write(state.velocity);
    }
    i32::from(settled)
}

/// # Safety
/// Both path pointers must refer to readable NUL-terminated strings.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_morph_animation_create(
    from_svg_utf8: *const c_char,
    to_svg_utf8: *const c_char,
    samples_per_stroke: u32,
    reduced_motion: u8,
) -> *mut WinshotMorphAnimation {
    let create = || {
        MorphAnimation::new(
            unsafe { path(from_svg_utf8)? },
            unsafe { path(to_svg_utf8)? },
            samples_per_stroke,
            reduced_motion != 0,
        )
    };
    create().map_or(ptr::null_mut(), |anim| {
        Box::into_raw(Box::new(WinshotMorphAnimation(anim)))
    })
}

/// # Safety
/// A nonnull pointer must be a live handle returned by animation_create.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_morph_animation_destroy(animation: *mut WinshotMorphAnimation) {
    if !animation.is_null() {
        drop(unsafe { Box::from_raw(animation) });
    }
}

/// # Safety
/// The animation must be live and the new path must be a readable NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_morph_animation_retarget(
    animation: *mut WinshotMorphAnimation,
    to_svg_utf8: *const c_char,
) -> i32 {
    status(|| unsafe { handle_mut(animation)?.0.retarget(path(to_svg_utf8)?) })
}

/// # Safety
/// The animation must be live and exclusively accessible for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_morph_animation_step(
    animation: *mut WinshotMorphAnimation,
    dt_seconds: f32,
) -> i32 {
    let step = || unsafe { handle_mut(animation)?.0.step(dt_seconds) };
    step().map_or(-1, i32::from)
}

/// # Safety
/// A nonnull pointer must be a live animation handle.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_morph_animation_stroke_count(
    animation: *const WinshotMorphAnimation,
) -> u32 {
    unsafe { handle(animation) }.map_or(0, |anim| anim.0.plan().stroke_count() as u32)
}

/// # Safety
/// The animation must be live and all nonempty output buffers must be writable and disjoint.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn winshot_morph_animation_eval(
    animation: *const WinshotMorphAnimation,
    out_points_xy_f32: *mut f32,
    out_points_cap: usize,
    out_stroke_counts: *mut u32,
    out_stroke_closed: *mut u8,
    out_stroke_alphas: *mut f32,
    out_stroke_cap: usize,
) -> i32 {
    status(|| {
        let anim = &unsafe { handle(animation)? }.0;
        let output = Output {
            points: out_points_xy_f32,
            points_cap: out_points_cap,
            counts: out_stroke_counts,
            closed: out_stroke_closed,
            alphas: out_stroke_alphas,
            stroke_cap: out_stroke_cap,
        };
        unsafe {
            output.write(
                anim.plan().samples_per_stroke(),
                anim.plan().frame(anim.progress())?,
            )
        }
    })
}

#[cfg(test)]
mod tests;
