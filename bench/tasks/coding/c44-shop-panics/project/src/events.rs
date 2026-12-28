/// What listeners are told.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Event {
    Restocked { name: String, count: u32 },
    Ordered { name: String, left: u32 },
    SoldOut { name: String },
}

impl Event {
    pub fn line(&self) -> String {
        match self {
            Event::Restocked { name, count } => format!("restocked {name} -> {count}"),
            Event::Ordered { name, left } => format!("ordered {name} -> {left}"),
            Event::SoldOut { name } => format!("sold out {name}"),
        }
    }
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
