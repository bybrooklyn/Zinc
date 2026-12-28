import { STEPS, DAYS } from "./steps.js";

const LABELS = { name: "Your name", email: "Email", phone: "Phone (if you like)", shirt: "Shirt size", lift: "I can give somebody a lift", message: "Message", health: "Health notes (allergies, a bad back...)" };

function field(name, v) {
  if (name === "days") {
    return `<fieldset id="days"><legend>Days</legend>${DAYS.map(([d, t]) => `<label><input type="checkbox" name="days" value="${d}"${v.includes(d) ? " checked" : ""}> ${t}</label>`).join("")}</fieldset>`;
  }
  if (name === "lift") return `<label><input type="checkbox" id="lift" name="lift"${v ? " checked" : ""}> ${LABELS.lift}</label>`;
  if (name === "shirt") return `<label for="shirt">${LABELS.shirt}</label><select id="shirt" name="shirt">${["S", "M", "L", "XL"].map((s) => `<option${s === v ? " selected" : ""}>${s}</option>`).join("")}</select>`;
  if (name === "message" || name === "health") return `<label for="${name}">${LABELS[name]}</label><textarea id="${name}" name="${name}">${v}</textarea>`;
  return `<label for="${name}">${LABELS[name]}</label><input id="${name}" name="${name}" type="${name === "email" ? "email" : "text"}" value="${v}">`;
}

export function render(s) {
  if (s.status === "sent") return `<p role="status">Thank you! We will write to you soon.</p>`;
  const step = STEPS[s.step];
  const errors = Object.values(s.errors);
  return [
    `<h2>Step ${s.step + 1} of ${STEPS.length}: ${step.title}</h2>`,
    errors.length ? `<ul class="errors">${errors.map((e) => `<li>${e}</li>`).join("")}</ul>` : "",
    s.status === "failed" ? `<p role="alert">Sending did not work. Please try again.</p>` : "",
    ...step.fields.map((f) => `<div class="field">${field(f, s.values[f])}</div>`),
    `<div class="buttons">`,
    s.step > 0 ? `<button type="button" data-do="back">Back</button>` : "",
    s.step < STEPS.length - 1 ? `<button type="button" data-do="next">Next</button>` : `<button type="button" data-do="submit">Send</button>`,
    `</div>`,
  ].join("\n");
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
