-- lua play.lua SAVE DAYS [OUT]   plays DAYS days of a farm with every mod in mods/
local save, days, out = arg[1], tonumber(arg[2]), arg[3]
if not (save and days) then io.stderr:write("usage: lua play.lua SAVE DAYS [OUT]\n"); os.exit(2) end

local engine = dofile("game/engine.luac")
local world = engine.load(save)
for name in io.popen("ls mods"):lines() do
  local ok, err = pcall(world.add_mod, world, name, "mods/" .. name .. "/main.lua")
  if not ok then print("mod " .. name .. " failed to load: " .. tostring(err)) end
end
world:run(days)
for _, line in ipairs(world.lines) do print(line) end
print(world:summary())
if out then world:save(out) end
Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
