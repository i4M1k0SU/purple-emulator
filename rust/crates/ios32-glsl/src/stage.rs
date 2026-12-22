//! The two stages of a program, and what there is one of for each.

use std::ops::{Index, IndexMut};

/// Which of a program's two shaders something belongs to.
///
/// Nearly everything the translator writes is written twice, once for each, and differs between
/// the two in a word: the prefix of a helper, the struct an entry point is handed. Those words are
/// asked of the stage here, so that a table of one stage cannot be read with the other's spelling.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Stage {
    Vertex,
    Fragment,
}

impl Stage {
    /// Both, in the order a program is read and written: the vertex stage first.
    pub const BOTH: [Stage; 2] = [Stage::Vertex, Stage::Fragment];

    /// What a refusal calls the stage's shader.
    pub fn name(self) -> &'static str {
        match self {
            Stage::Vertex => "vertex",
            Stage::Fragment => "fragment",
        }
    }

    /// What goes in front of a helper function's name. The two stages may each have a function of
    /// one name, and in MSL the two are in one file.
    pub(crate) fn helper_prefix(self) -> &'static str {
        match self {
            Stage::Vertex => "vsf_",
            Stage::Fragment => "fsf_",
        }
    }

    /// What goes in front of the name of a struct the stage declares, for the same reason.
    pub(crate) fn struct_prefix(self) -> &'static str {
        match self {
            Stage::Vertex => "ios32_vs_",
            Stage::Fragment => "ios32_fs_",
        }
    }

    /// The function the stage's main() becomes.
    pub(crate) fn main_name(self) -> &'static str {
        match self {
            Stage::Vertex => "ios32_vs_main",
            Stage::Fragment => "ios32_fs_main",
        }
    }
}

/// One of something for each stage, asked for by the stage.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct PerStage<T> {
    pub vertex: T,
    pub fragment: T,
}

impl<T> Index<Stage> for PerStage<T> {
    type Output = T;

    fn index(&self, stage: Stage) -> &T {
        match stage {
            Stage::Vertex => &self.vertex,
            Stage::Fragment => &self.fragment,
        }
    }
}

impl<T> IndexMut<Stage> for PerStage<T> {
    fn index_mut(&mut self, stage: Stage) -> &mut T {
        match stage {
            Stage::Vertex => &mut self.vertex,
            Stage::Fragment => &mut self.fragment,
        }
    }
}
