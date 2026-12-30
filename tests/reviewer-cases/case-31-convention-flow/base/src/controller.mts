import { summary, type Report } from "./state.mts";
import { render } from "./view.mts";

export function show(report: Report) {
  return render(summary(report));
}
