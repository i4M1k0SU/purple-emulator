//! The directory a bundle is written into, and the directories made in it on the way to a member.

use std::fs::DirBuilder;
use std::io;
use std::os::unix::fs::DirBuilderExt;

use crate::names::{components, path_of};

/// Where the bundle's contents go: a directory that exists, named without a separator at its end.
pub(crate) struct Destination<'a> {
    pub(crate) root: &'a [u8],
}

fn mkdir(path: &[u8]) -> io::Result<()> {
    match DirBuilder::new().mode(0o755).create(path_of(path)) {
        Err(e) if e.kind() != io::ErrorKind::AlreadyExists => Err(e),
        _ => Ok(()),
    }
}

impl<'a> Destination<'a> {
    pub fn new(mut dest: &'a [u8]) -> Self {
        while let [rest @ .., b'/'] = dest
            && !rest.is_empty()
        {
            dest = rest;
        }
        Destination { root: dest }
    }

    /// The path of the member at `rel`.
    pub fn path(&self, rel: &[u8]) -> Vec<u8> {
        [self.root, b"/", rel].concat()
    }

    /// The path of every directory on the way to `rel`, outermost first. Not `rel`'s own.
    pub fn parents<'r>(&self, rel: &'r [u8]) -> impl Iterator<Item = Vec<u8>> + use<'r> {
        let mut on_the_way = components(rel);
        on_the_way.next_back();
        on_the_way.scan(self.root.to_vec(), |path, part| {
            path.push(b'/');
            path.extend_from_slice(part);
            Some(path.clone())
        })
    }

    /// Makes every directory on the way to `rel`. Not the file's own name.
    pub fn make_parents(&self, rel: &[u8]) -> io::Result<()> {
        self.parents(rel).try_for_each(|dir| mkdir(&dir))
    }

    pub fn make_directory(&self, rel: &[u8]) -> io::Result<()> {
        self.make_parents(rel)?;
        mkdir(&self.path(rel))
    }
}
