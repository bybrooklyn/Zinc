import { HeatClient } from "../lib/client.js";
import { pretendController } from "../lib/pretend.js";
import { snapshot, render } from "../lib/dashboard.js";
import { describe } from "../lib/plan.js";

const client = new HeatClient(pretendController());
try {
  console.log(render(await snapshot(client)));
  console.log(describe(await client.readWeek()));
} catch (e) {
  console.error("hearth:", e.message);
  process.exitCode = 1;
}
client.close();
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
