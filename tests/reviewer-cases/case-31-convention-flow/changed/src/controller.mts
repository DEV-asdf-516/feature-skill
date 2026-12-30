import { summary, type Report } from "./state.mts";
import { render } from "./view.mts";

export function show(report: Report) {
  const result = summary(report);
  if (result.kind === "missing") return "Unavailable";
  if (result.report.title === undefined) throw new Error("Missing title");
  return render(result.report.title, result.report.events);
}
