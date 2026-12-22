//! The links of a bundle, made once everything they could name is written.

use std::fs;
use std::os::unix::ffi::OsStringExt;
use std::os::unix::fs::symlink;

use crate::destination::Destination;
use crate::names::{components, path_of};

/// A link member, kept until everything else is written.
pub(crate) struct PendingLink {
    pub rel: Vec<u8>,
    pub target: Vec<u8>,
}

/// What became of one attempt at a link.
enum Attempt {
    Made,
    /// What it names is not there yet. Another link may be it.
    NotYet,
    /// It is not one this makes, and nothing of it is left.
    Dropped,
}

/// The bundle-relative path `target` names, read from the directory that holds `rel` component by
/// component and without following anything. None where the target is absolute, climbs out of the
/// bundle, or is the bundle itself.
fn link_target_inside(rel: &[u8], target: &[u8]) -> Option<Vec<u8>> {
    if target.is_empty() || target.first() == Some(&b'/') || target.contains(&0) {
        return None;
    }
    let mut parts: Vec<&[u8]> = components(rel).collect();
    // The link's own name: the target is read from the directory it is in.
    parts.pop();
    for part in components(target) {
        match part {
            b".." => {
                parts.pop()?;
            }
            b"" | b"." => {}
            _ => parts.push(part),
        }
    }
    let named = parts.join(&b"/"[..]);
    (!named.is_empty()).then_some(named)
}

/// `path` with every link in it followed, or None where it leads nowhere.
fn real_path(path: &[u8]) -> Option<Vec<u8>> {
    fs::canonicalize(path_of(path)).ok().map(|real| real.into_os_string().into_vec())
}

/// Whether `path` is `dir` or something under it; both already real.
fn is_within(path: &[u8], dir: &[u8]) -> bool {
    path == dir || path.strip_prefix(dir).is_some_and(|rest| rest.first() == Some(&b'/'))
}

impl Destination<'_> {
    /// Whether every directory on the way to `rel` is a directory itself and not a link to one, so
    /// that what is made at `rel` is made where its name says.
    fn parents_are_directories(&self, rel: &[u8]) -> bool {
        self.parents(rel).all(|dir| fs::symlink_metadata(path_of(&dir)).is_ok_and(|st| st.file_type().is_dir()))
    }

    /// Makes the links that stay inside the bundle, and no other.
    ///
    /// A link inside a bundle is how a developer gave one directory a second name, and a device's
    /// installer kept it, so a path through it opened there. Dropped, the same path is a missing file
    /// the app never planned for.
    ///
    /// Only a link that stays inside the bundle is made. Its target is relative; read from the link's
    /// own directory without following anything it stays in the bundle, and is neither that directory
    /// nor one above it; every directory on the way to the link is a directory and not an earlier
    /// link; and once made, what it resolves to exists, is inside the bundle, and is not a directory
    /// the link itself is in. Anything else -- an absolute target, one that climbs out, one that leads
    /// nowhere, one that would make the bundle contain itself -- is not there afterwards, as no link
    /// was before. So nothing written through a link, then or later, leaves the bundle, and a walk
    /// that follows links ends.
    ///
    /// What a link resolves to cannot change after it is checked: every member that is not a link is
    /// already written, and a later link is only ever made at a name nothing has. A link to a link not
    /// made yet is tried again in the next round; a round that makes nothing ends it, which is also
    /// where two links that name each other end.
    ///
    /// Nothing here fails the install. A link that cannot be made is a path the app will not find,
    /// which is what every link was before this.
    pub(crate) fn make_links(&self, mut links: Vec<PendingLink>) {
        if links.is_empty() {
            return;
        }
        let Some(real_root) = real_path(self.root) else { return };
        let mut made = true;
        while made && !links.is_empty() {
            made = false;
            let mut later = Vec::new();
            for l in links {
                match self.make_link(&real_root, &l) {
                    Attempt::Made => made = true,
                    Attempt::NotYet => later.push(l),
                    Attempt::Dropped => {}
                }
            }
            links = later;
        }
    }

    /// One link, made and then asked where it really leads before it is kept.
    fn make_link(&self, real_root: &[u8], l: &PendingLink) -> Attempt {
        let Some(named) = link_target_inside(&l.rel, &l.target) else { return Attempt::Dropped };
        if is_within(&l.rel, &named) {
            return Attempt::Dropped;
        }
        if self.make_parents(&l.rel).is_err() || !self.parents_are_directories(&l.rel) {
            return Attempt::Dropped;
        }
        let path = self.path(&l.rel);
        if symlink(path_of(&l.target), path_of(&path)).is_err() {
            return Attempt::Dropped;
        }
        let Some(real) = real_path(&path) else {
            let _ = fs::remove_file(path_of(&path));
            return Attempt::NotYet;
        };
        let slash = path.iter().rposition(|&b| b == b'/').unwrap_or(0);
        let holder = path.get(..slash).and_then(real_path);
        if real == real_root || !is_within(&real, real_root) || holder.is_none_or(|holder| is_within(&holder, &real)) {
            let _ = fs::remove_file(path_of(&path));
            return Attempt::Dropped;
        }
        Attempt::Made
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_target_is_read_from_the_links_own_directory_and_stays_inside_or_is_none() {
        assert_eq!(link_target_inside(b"a/b/link", b"../c"), Some(b"a/c".to_vec()));
        assert_eq!(link_target_inside(b"link", b"./fonts//x/"), Some(b"fonts/x".to_vec()));
        assert_eq!(link_target_inside(b"a/link", b"b/../../c"), Some(b"c".to_vec()));
        // Absolute, empty, holding a NUL, climbing out, and the bundle itself.
        let none: [(&[u8], &[u8]); 5] =
            [(b"a/link", b"/etc"), (b"link", b""), (b"link", b"a\0b"), (b"a/link", b"../.."), (b"a/link", b"..")];
        for (rel, target) in none {
            assert_eq!(link_target_inside(rel, target), None);
        }
        assert!(is_within(b"/r/a", b"/r") && is_within(b"/r", b"/r") && !is_within(b"/ra", b"/r"));
    }
}
