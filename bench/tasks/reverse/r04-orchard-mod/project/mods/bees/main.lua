-- Bees: hives make honey, honey is sold at the weekly market.
local PRICE = 12        -- coins a jar
local GOLD_AT = 100     -- jars made before the golden jar arrives

local function apples()
  local n = 0
  for _, tree in ipairs(game.trees()) do
    if tree.kind == "apple" then n = n + 1 end
  end
  return n
end

game.on("day", function(day)
  local d = game.data("bees")
  d.hives, d.made = d.hives or 0, d.made or 0

  local boxes = game.count_item("hive_box")
  if boxes > 0 and game.take("hive_box", boxes) then
    d.hives = d.hives + boxes
    game.log("bees: " .. boxes .. " new hive(s), now " .. d.hives)
  end

  local season = game.season()
  if season == "spring" or season == "summer" then
    local jars = d.hives
    if apples() >= 5 then jars = jars * 2 end   -- blossom
    game.give("honey", jars)
    d.made = d.made + jars
    if d.made >= GOLD_AT and not d.golden then
      d.golden = true
      game.give("gold_jar", 1)
      game.log("bees: a golden jar!")
    end
  end

  if day % 7 == 0 then
    local jars = game.count_item("honey")
    if jars > 0 and game.take("honey", jars) then
      game.add_money(jars * PRICE)
      game.log("bees: sold " .. jars .. " jar(s) at market")
    end
  end
end)
Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
