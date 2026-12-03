# Static deploy target — Installation

Primary audience: TAPPaaS admin.

An Environment normally asks for it, and you approve the request:

```bash
itsm-manager request list
itsm-manager request approve <id> --apply
```

Approving installs it in the Environment that asked, named as it asked (`<environment>-<name>`).
The site console offers the same as the itsm-manager's buttons.

To install one yourself:

```bash
module-manager add static-target --environment <environment> --instance <environment>-<name>
```

It serves nothing until the devops Stack's manager tells it what to follow:

```bash
devops-manager target add <owner>/<repository> --module <instance> --line staging --store <builds> --status-account <account> --apply
```

## Check it

```bash
./test.sh <instance>
```
