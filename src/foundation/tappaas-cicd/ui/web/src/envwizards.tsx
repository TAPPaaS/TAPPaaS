// envwizards.tsx — the Wizards page: the guided sequences the installed Stack
// managers declare (their cmdb-model.json's wizards), a panel each, grouped
// under the manager's Stack as the menu names it (envmodel.ts wizardGroups).
// A panel's button opens the wizard as a dialog (envwizard.tsx). The dialog's
// address is /wizards/<path>: a link to it, a reload and the browser's back
// button all do what they say.

import { useRead } from "./api";
import { EnvModel, WIZARDS_PATH, wizardGroups, wizardPath } from "./envmodel";
import { EnvWizardDialog } from "./envwizard";
import { ReadState, navigate, since } from "./ui";
import { WizardCard } from "./wizard";

export function EnvWizards({ open }: { open: string | null }) {
  const m = useRead<EnvModel>("cmdb/model", 120_000);
  const model = m.env?.data ?? null;
  const groups = wizardGroups(model);
  const opened = open ? (model?.wizards?.find((w) => w.path === open) ?? null) : null;
  return (
    <div className="page">
      <div className="page-head">
        <h1>Wizards</h1>
        <span className="muted">guided sequences the installed Stack managers offer · read {since(m.env?.at)}</span>
      </div>
      <ReadState env={m.env} failure={m.failure} what="the Stack managers' wizards" />
      {model && open && !opened ? <p className="readstate readstate-warn">No installed Stack manager offers that wizard.</p> : null}
      {model && groups.length === 0 ? <p className="muted">No installed Stack manager offers a wizard.</p> : null}
      {groups.map((g) => (
        <section key={g.key} className="wizard-group">
          <h2>{g.heading}</h2>
          <div className="wizard-cards">
            {g.wizards.map((w) => (
              <WizardCard
                key={w.path}
                title={w.title}
                on={w.path === open}
                action={
                  <button className="btn" onClick={() => navigate(wizardPath(w.path))}>
                    {w.title}…
                  </button>
                }
              >
                {w.about ?? `${w.steps.length} ${w.steps.length === 1 ? "step" : "steps"}.`}
              </WizardCard>
            ))}
          </div>
        </section>
      ))}
      {opened ? <EnvWizardDialog key={opened.path} w={opened} onClose={() => navigate(WIZARDS_PATH)} /> : null}
    </div>
  );
}
