export const DAYS = [["fri", "Friday"], ["sat", "Saturday"], ["sun", "Sunday"]];

export const STEPS = [
  { title: "About you", fields: ["name", "email", "phone"] },
  { title: "When can you help?", fields: ["days", "shirt", "lift"] },
  { title: "Anything we should know?", fields: ["message", "health"] },
];

export const PRIVATE = ["health"];

export function empty() {
  return { name: "", email: "", phone: "", days: [], shirt: "M", lift: false, message: "", health: "" };
}

export function check(step, values) {
  const errors = {};
  const want = STEPS[step].fields;
  if (want.includes("name") && !values.name.trim()) errors.name = "Please tell us your name.";
  if (want.includes("email") && !/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(values.email.trim())) errors.email = "That does not look like an email address.";
  if (want.includes("phone") && values.phone && !/^[\d +()-]{6,}$/.test(values.phone)) errors.phone = "Please use digits, or leave it empty.";
  if (want.includes("days") && values.days.length === 0) errors.days = "Pick at least one day.";
  if (want.includes("message") && values.message.length > 500) errors.message = "Please keep it under 500 characters.";
  return errors;
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
