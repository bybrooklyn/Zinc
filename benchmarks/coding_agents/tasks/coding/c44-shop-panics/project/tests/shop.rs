use shop::{Shop, ShopError};

#[test]
fn order_takes_from_stock() {
    let s = Shop::new();
    s.add("mug", 3);
    s.order(&[("mug", 2)]).unwrap();
    assert_eq!(s.count("mug"), Some(1));
    assert_eq!(s.order(&[("mug", 2)]), Err(ShopError::NotEnough { name: "mug".into(), have: 1 }));
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
