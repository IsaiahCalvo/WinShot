pub(super) struct SeededRandom {
    state: [i32; 56],
    index: usize,
    other: usize,
}

impl SeededRandom {
    pub(super) fn new(seed: i32) -> Self {
        const PRIME: i32 = i32::MAX;
        let mut state = [0i32; 56];
        let mut a = 161_803_398 - seed.saturating_abs();
        let mut b = 1;
        state[55] = a;
        for i in 1..55 {
            state[(21 * i) % 55] = b;
            b = a.wrapping_sub(b);
            if b < 0 {
                b = b.wrapping_add(PRIME);
            }
            a = state[(21 * i) % 55];
        }
        for _ in 0..4 {
            for i in 1..56 {
                state[i] = state[i].wrapping_sub(state[1 + (i + 30) % 55]);
                if state[i] < 0 {
                    state[i] = state[i].wrapping_add(PRIME);
                }
            }
        }
        Self {
            state,
            index: 0,
            other: 21,
        }
    }

    #[inline(always)]
    pub(super) fn next(&mut self, min: i32, max: i32) -> i32 {
        self.index = if self.index == 55 { 1 } else { self.index + 1 };
        self.other = if self.other == 55 { 1 } else { self.other + 1 };
        let mut value = self.state[self.index].wrapping_sub(self.state[self.other]);
        if value == i32::MAX {
            value -= 1;
        }
        if value < 0 {
            value = value.wrapping_add(i32::MAX);
        }
        self.state[self.index] = value;
        // The mosaic uses ranges of 25 and 53. For either range, the
        // smallest nonzero distance from an integer is 1/i32::MAX, well
        // above the rounding error in System.Random's double scaling.
        let product = u64::from(value.max(0) as u32) * u64::from((max - min) as u32);
        ((product + 1 + (product >> 31)) >> 31) as i32 + min
    }
}
