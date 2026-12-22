//! A ring of fixed capacity between one producer and one consumer, which never allocates once made and
//! never waits: a push to a full ring and a pop from an empty one say so and return.
//!
//! The mixer has two: the commands, from the API thread to whoever renders, and the events, from the
//! render thread back (the hook for delivering source notifications later). A ring is made as its two
//! ends, a [`Producer`] and a [`Consumer`], neither of which can be copied: pushing takes the producer
//! by `&mut`, and popping the consumer, so that one thread at a time pushes and one pops is what the
//! borrow checker already holds whoever owns them.
//!
//! The ends share the ring through an `Arc`: the two owners are on two threads and are dropped
//! apart. Nothing is allocated or freed once both are made but the ring itself, with the last of them.

#![expect(
    unsafe_code,
    reason = "the slots are cells one end writes and the other reads, and the ring says why that is sound"
)]

use std::cell::UnsafeCell;
use std::mem::MaybeUninit;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

/// A new ring holding up to `capacity` items, rounded up to a power of two, as its two ends.
pub(crate) fn ring<T: Copy>(capacity: usize) -> (Producer<T>, Consumer<T>) {
    let r = Arc::new(Ring::new(capacity));
    (Producer(Arc::clone(&r)), Consumer(r))
}

/// The end items are pushed at: one, and not `Clone`.
pub(crate) struct Producer<T: Copy>(Arc<Ring<T>>);

/// The end items are popped at: one, and not `Clone`.
pub(crate) struct Consumer<T: Copy>(Arc<Ring<T>>);

impl<T: Copy> Producer<T> {
    /// One item in, or the item back if the ring is full.
    pub(crate) fn push(&mut self, item: T) -> Result<(), T> {
        // SAFETY: `&mut self` on the ring's only producer: no other push runs.
        if unsafe { self.0.push(item) } { Ok(()) } else { Err(item) }
    }
}

impl<T: Copy> Consumer<T> {
    /// The oldest item out, or none.
    pub(crate) fn pop(&mut self) -> Option<T> {
        // SAFETY: `&mut self` on the ring's only consumer: no other pop runs.
        unsafe { self.0.pop() }
    }

    /// How many are waiting, as near as this end can tell.
    #[cfg(test)]
    pub(crate) fn len(&self) -> usize {
        self.0.len()
    }
}

struct Ring<T: Copy> {
    slots: Box<[UnsafeCell<MaybeUninit<T>>]>,
    mask: usize,
    // The next slot to read, written by the consumer alone, and the next to write, by the producer
    // alone. Both only grow; their difference is how many are in the ring.
    head: AtomicUsize,
    tail: AtomicUsize,
}

// SAFETY: a slot is written only by the one producer, before `tail` is released past it, and read
// only by the one consumer, after it has acquired that `tail` and before it releases `head` past the
// slot -- so no slot is ever written and read at once, and what is read is a whole `T` the producer
// finished writing. The `T`s that cross are `Send`.
unsafe impl<T: Copy + Send> Sync for Ring<T> {}

impl<T: Copy> Ring<T> {
    fn new(capacity: usize) -> Self {
        let n = capacity.max(2).next_power_of_two();
        let slots = (0..n).map(|_| UnsafeCell::new(MaybeUninit::uninit())).collect();
        Ring { slots, mask: n - 1, head: AtomicUsize::new(0), tail: AtomicUsize::new(0) }
    }

    #[cfg(test)]
    fn len(&self) -> usize {
        self.tail.load(Ordering::Acquire).wrapping_sub(self.head.load(Ordering::Acquire))
    }

    /// One item in, or false if the ring is full.
    ///
    /// # Safety
    ///
    /// No other thread pushes to this ring while this runs.
    unsafe fn push(&self, item: T) -> bool {
        let tail = self.tail.load(Ordering::Relaxed);
        let head = self.head.load(Ordering::Acquire);
        if tail.wrapping_sub(head) > self.mask {
            return false;
        }
        let Some(slot) = self.slots.get(tail & self.mask) else { return false };
        // SAFETY: the slot is past `head`, so the consumer is not reading it, and this is the only
        // producer, so nothing else writes it; it is the consumer's only once `tail` says so below.
        unsafe { (*slot.get()).write(item) };
        self.tail.store(tail.wrapping_add(1), Ordering::Release);
        true
    }

    /// The oldest item out, or none.
    ///
    /// # Safety
    ///
    /// No other thread pops from this ring while this runs.
    unsafe fn pop(&self) -> Option<T> {
        let head = self.head.load(Ordering::Relaxed);
        let tail = self.tail.load(Ordering::Acquire);
        if head == tail {
            return None;
        }
        let slot = self.slots.get(head & self.mask)?;
        // SAFETY: the slot is before `tail`, which was acquired above, so the producer finished
        // writing a whole `T` in it and will not write it again until `head` is released past it;
        // this is the only consumer.
        let item = unsafe { (*slot.get()).assume_init() };
        self.head.store(head.wrapping_add(1), Ordering::Release);
        Some(item)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_ring_keeps_its_order_says_when_it_is_full_and_wraps() {
        let (mut tx, mut rx) = ring::<u32>(3);
        assert_eq!([tx.push(1), tx.push(2), tx.push(3), tx.push(4)], [Ok(()); 4]);
        assert_eq!(tx.push(5), Err(5));
        assert_eq!(rx.len(), 4);
        assert_eq!((rx.pop(), rx.pop()), (Some(1), Some(2)));
        assert_eq!((tx.push(5), tx.push(6)), (Ok(()), Ok(())));
        assert_eq!((rx.pop(), rx.pop(), rx.pop(), rx.pop(), rx.pop()), (Some(3), Some(4), Some(5), Some(6), None));
    }

    #[test]
    fn a_ring_hands_every_item_across_threads_in_order() {
        let (mut tx, mut rx) = ring::<u64>(64);
        std::thread::scope(|scope| {
            scope.spawn(move || {
                for i in 0..100_000u64 {
                    while tx.push(i).is_err() {
                        std::hint::spin_loop();
                    }
                }
            });
            let mut next = 0u64;
            while next < 100_000 {
                if let Some(v) = rx.pop() {
                    assert_eq!(v, next);
                    next += 1;
                }
            }
        });
    }
}
