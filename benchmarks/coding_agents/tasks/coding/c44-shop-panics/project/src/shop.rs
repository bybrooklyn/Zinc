use std::cell::RefCell;
use std::collections::HashMap;
use std::rc::Rc;

use crate::events::Event;

#[derive(Debug, PartialEq, Eq)]
pub enum ShopError {
    Unknown(String),
    NotEnough { name: String, have: u32 },
}

#[derive(Clone)]
struct Item {
    count: u32,
}

type Listener = Box<dyn FnMut(&Event)>;

#[derive(Default)]
struct Inner {
    items: HashMap<String, Item>,
    log: Vec<String>,
    listeners: Vec<Listener>,
}

impl Inner {
    fn emit(&mut self, event: Event) {
        self.log.push(event.line());
        for listener in self.listeners.iter_mut() {
            listener(&event);
        }
    }
}

#[derive(Clone, Default)]
pub struct Shop {
    inner: Rc<RefCell<Inner>>,
}

impl Shop {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn add(&self, name: &str, count: u32) {
        let mut inner = self.inner.borrow_mut();
        inner.items.entry(name.to_string()).or_insert(Item { count: 0 }).count += count;
    }

    pub fn count(&self, name: &str) -> Option<u32> {
        self.inner.borrow().items.get(name).map(|i| i.count)
    }

    pub fn restock(&self, name: &str, n: u32) -> Result<(), ShopError> {
        let mut inner = self.inner.borrow_mut();
        // cloned so that we do not hold a borrow into the map while emitting
        let Some(mut item) = inner.items.get(name).cloned() else {
            return Err(ShopError::Unknown(name.to_string()));
        };
        item.count += n;
        inner.emit(Event::Restocked { name: name.to_string(), count: item.count });
        Ok(())
    }

    pub fn order(&self, lines: &[(&str, u32)]) -> Result<(), ShopError> {
        let mut inner = self.inner.borrow_mut();
        for &(name, n) in lines {
            let mut item = inner.items.remove(name).ok_or_else(|| ShopError::Unknown(name.to_string()))?;
            if item.count < n {
                return Err(ShopError::NotEnough { name: name.to_string(), have: item.count });
            }
            item.count -= n;
            let left = item.count;
            inner.items.insert(name.to_string(), item);
            inner.emit(Event::Ordered { name: name.to_string(), left });
            if left == 0 {
                inner.emit(Event::SoldOut { name: name.to_string() });
            }
        }
        Ok(())
    }

    pub fn history(&self) -> Vec<String> {
        std::mem::take(&mut self.inner.borrow_mut().log)
    }

    pub fn subscribe(&self, listener: impl FnMut(&Event) + 'static) {
        self.inner.borrow_mut().listeners.push(Box::new(listener));
    }
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
