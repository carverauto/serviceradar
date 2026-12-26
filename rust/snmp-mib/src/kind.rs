/// What an OID stands for.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(u8)]
pub enum Kind {
    /// A named point in the tree: module, group, product or enterprise identity.
    Node = 0,
    Scalar = 1,
    Table = 2,
    Row = 3,
    Column = 4,
    /// A notification or an SMIv1 trap.
    Notification = 5,
    /// A name from the enterprise number registry. It is an organisation, not a MIB name.
    Enterprise = 6,
}

impl Kind {
    pub(crate) fn from_code(code: u8) -> Option<Self> {
        [
            Self::Node,
            Self::Scalar,
            Self::Table,
            Self::Row,
            Self::Column,
            Self::Notification,
            Self::Enterprise,
        ]
        .into_iter()
        .find(|kind| *kind as u8 == code)
    }
}
