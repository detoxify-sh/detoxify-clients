//! The result cache: a least-recently-used map with a time to live.
//!
//! Written here rather than taken from a crate to keep the client's dependencies to the few it
//! needs. Entries live in a `Vec` and are chained, most recently used first, by index; a
//! `HashMap` finds an entry's index. Removing an entry moves the last one into its slot, so the
//! `Vec` never has holes and every operation is O(1).
//!
//! Reading an entry makes it recently used but does not extend its life: its age is measured
//! from when it was stored, so a result read constantly is still refetched after `max_age`
//! (and a change of model on the server is picked up).

use std::borrow::Borrow;
use std::collections::HashMap;
use std::hash::Hash;
use std::time::{Duration, Instant};

const NIL: usize = usize::MAX;

struct Entry<K, V> {
    key: K,
    value: V,
    stored_at: Instant,
    /// Toward the most recently used end.
    newer: usize,
    /// Toward the least recently used end.
    older: usize,
}

pub(crate) struct LruMap<K, V> {
    max_size: usize,
    max_age: Option<Duration>,
    index: HashMap<K, usize>,
    entries: Vec<Entry<K, V>>,
    newest: usize,
    oldest: usize,
}

impl<K: Hash + Eq + Clone, V> LruMap<K, V> {
    /// A map that keeps at most `max_size` entries (0 keeps none), each for `max_age` after it
    /// was stored (`None`: until it is evicted).
    pub(crate) fn new(max_size: usize, max_age: Option<Duration>) -> Self {
        Self {
            max_size,
            max_age,
            index: HashMap::new(),
            entries: Vec::new(),
            newest: NIL,
            oldest: NIL,
        }
    }

    #[cfg(test)]
    pub(crate) fn len(&self) -> usize {
        self.entries.len()
    }

    /// The value for `key` if it is still fresh at `now`, made the most recently used. A stale
    /// entry is dropped.
    pub(crate) fn get<Q>(&mut self, key: &Q, now: Instant) -> Option<&V>
    where
        K: Borrow<Q>,
        Q: Hash + Eq + ?Sized,
    {
        let slot = *self.index.get(key)?;
        let age = now.saturating_duration_since(self.entries[slot].stored_at);

        if self.max_age.is_some_and(|max_age| age >= max_age) {
            self.remove_slot(slot);

            return None;
        }
        self.unlink(slot);
        self.push_newest(slot);

        Some(&self.entries[slot].value)
    }

    /// Stores `value` as fetched at `now`, evicting the least recently used entry if full.
    pub(crate) fn insert(&mut self, key: K, value: V, now: Instant) {
        if self.max_size == 0 {
            return;
        }
        if let Some(&slot) = self.index.get(&key) {
            self.remove_slot(slot);
        }
        if self.entries.len() >= self.max_size {
            self.remove_slot(self.oldest);
        }
        let slot = self.entries.len();

        self.entries.push(Entry {
            key: key.clone(),
            value,
            stored_at: now,
            newer: NIL,
            older: NIL,
        });
        self.index.insert(key, slot);
        self.push_newest(slot);
    }

    pub(crate) fn clear(&mut self) {
        self.index.clear();
        self.entries.clear();
        self.newest = NIL;
        self.oldest = NIL;
    }

    fn unlink(&mut self, slot: usize) {
        let (newer, older) = (self.entries[slot].newer, self.entries[slot].older);

        match newer {
            NIL => self.newest = older,
            newer => self.entries[newer].older = older,
        }
        match older {
            NIL => self.oldest = newer,
            older => self.entries[older].newer = newer,
        }
    }

    fn push_newest(&mut self, slot: usize) {
        self.entries[slot].newer = NIL;
        self.entries[slot].older = self.newest;
        match self.newest {
            NIL => self.oldest = slot,
            newest => self.entries[newest].newer = slot,
        }
        self.newest = slot;
    }

    fn remove_slot(&mut self, slot: usize) {
        self.unlink(slot);
        let removed = self.entries.swap_remove(slot);

        self.index.remove(&removed.key);
        // The last entry now sits in `slot`: point its neighbours and its index at it.
        if slot < self.entries.len() {
            let (newer, older) = (self.entries[slot].newer, self.entries[slot].older);

            match newer {
                NIL => self.newest = slot,
                newer => self.entries[newer].older = slot,
            }
            match older {
                NIL => self.oldest = slot,
                older => self.entries[older].newer = slot,
            }
            if let Some(index) = self.index.get_mut(&self.entries[slot].key) {
                *index = slot;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const HOUR: Duration = Duration::from_secs(3600);

    fn keys(map: &LruMap<String, u32>) -> Vec<String> {
        let mut keys = Vec::new();
        let mut slot = map.newest;

        while slot != NIL {
            keys.push(map.entries[slot].key.clone());
            slot = map.entries[slot].older;
        }

        keys
    }

    #[test]
    fn returns_what_was_stored() {
        let now = Instant::now();
        let mut map = LruMap::new(3, Some(HOUR));

        map.insert("a".to_string(), 1, now);
        assert_eq!(map.get("a", now), Some(&1));
        assert_eq!(map.get("b", now), None);
    }

    #[test]
    fn evicts_the_least_recently_used() {
        let now = Instant::now();
        let mut map = LruMap::new(2, None);

        map.insert("a".to_string(), 1, now);
        map.insert("b".to_string(), 2, now);
        // Reading `a` makes `b` the least recently used.
        assert_eq!(map.get("a", now), Some(&1));
        map.insert("c".to_string(), 3, now);
        assert_eq!(map.get("b", now), None);
        assert_eq!(map.get("a", now), Some(&1));
        assert_eq!(map.get("c", now), Some(&3));
        assert_eq!(map.len(), 2);
    }

    #[test]
    fn replacing_a_key_keeps_one_entry_and_restarts_its_age() {
        let start = Instant::now();
        let mut map = LruMap::new(2, Some(HOUR));

        map.insert("a".to_string(), 1, start);
        map.insert("a".to_string(), 2, start + HOUR / 2);
        assert_eq!(map.len(), 1);
        assert_eq!(map.get("a", start + HOUR), Some(&2));
    }

    #[test]
    fn expires_by_age_since_stored_however_often_read() {
        let start = Instant::now();
        let mut map = LruMap::new(10, Some(HOUR));

        map.insert("a".to_string(), 1, start);
        assert_eq!(map.get("a", start + HOUR / 2), Some(&1));
        assert_eq!(
            map.get("a", start + HOUR - Duration::from_millis(1)),
            Some(&1)
        );
        assert_eq!(map.get("a", start + HOUR), None);
        assert_eq!(map.len(), 0);
    }

    #[test]
    fn without_a_max_age_keeps_entries_until_evicted() {
        let start = Instant::now();
        let mut map = LruMap::new(10, None);

        map.insert("a".to_string(), 1, start);
        assert_eq!(map.get("a", start + HOUR * 24 * 365), Some(&1));
    }

    #[test]
    fn size_zero_keeps_nothing() {
        let now = Instant::now();
        let mut map = LruMap::new(0, Some(HOUR));

        map.insert("a".to_string(), 1, now);
        assert_eq!(map.len(), 0);
        assert_eq!(map.get("a", now), None);
    }

    #[test]
    fn clear_empties_it() {
        let now = Instant::now();
        let mut map = LruMap::new(3, None);

        map.insert("a".to_string(), 1, now);
        map.insert("b".to_string(), 2, now);
        map.clear();
        assert_eq!(map.len(), 0);
        assert_eq!(map.get("a", now), None);
        map.insert("c".to_string(), 3, now);
        assert_eq!(keys(&map), ["c"]);
    }

    /// Checks the chain and the index against a plain model through many mixed operations,
    /// since the slot shuffling in `remove_slot` is where a bug would hide.
    #[test]
    fn agrees_with_a_simple_model() {
        let start = Instant::now();
        let mut map = LruMap::new(5, Some(Duration::from_secs(40)));
        // Most recently used first, with the second each was stored at.
        let mut model: Vec<(String, u32, u64)> = Vec::new();
        let mut seed = 0x2545_f491_4f6c_dd1d_u64;

        for step in 0..5000_u64 {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            let key = format!("k{}", seed % 9);
            let now = start + Duration::from_secs(step);

            if seed % 3 == 0 {
                let found = map.get(&key, now).copied();
                let position = model.iter().position(|(k, _, _)| *k == key);
                let expected = match position {
                    Some(at) if step - model[at].2 >= 40 => {
                        model.remove(at);
                        None
                    }
                    Some(at) => {
                        let entry = model.remove(at);
                        let value = entry.1;

                        model.insert(0, entry);
                        Some(value)
                    }
                    None => None,
                };

                assert_eq!(found, expected, "step {step}");
            } else {
                let value = (seed % 1000) as u32;

                model.retain(|(k, _, _)| *k != key);
                if model.len() >= 5 {
                    model.pop();
                }
                model.insert(0, (key.clone(), value, step));
                map.insert(key, value, now);
            }
            let expected: Vec<String> = model.iter().map(|(k, _, _)| k.clone()).collect();

            assert_eq!(keys(&map), expected, "step {step}");
            assert_eq!(map.index.len(), map.entries.len());
            for (slot, entry) in map.entries.iter().enumerate() {
                assert_eq!(map.index[&entry.key], slot);
            }
        }
    }
}
