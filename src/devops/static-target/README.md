# Static deploy target

A small web server that follows one line of a project's builds. When the line gets a new build it
installs it, runs the build's own tests against itself, and puts the result on the commit as the
status `staging`. A release manager who is about to move `staging` on sees on that commit whether
it worked where it runs.

It is a module an **Environment asks the site for**: the devops Stack's wizard "Add a deploy
target" asks, a site administrator approves the request (itsm-manager), and the site installs it
in that Environment as `<environment>-<name>`. Then the devops Stack's manager tells it what to
follow (`devops-manager target add`).

## What it follows

The project's builds repository in Artifact Keeper (generic files, reached over https only), per
line:

| File | What it is |
|---|---|
| `<line>/latest` | the newest build's commit, one line of hex |
| `<line>/<commit>.tar.gz` | that build: the site's files at the top; `test/staging`, if there is one |
| `<line>/<commit>.sha256` | the build's SHA-256, as `sha256sum` prints it; the pipeline publishes it with the build |

A build without its `.sha256`, or that does not match it, is not installed: the commit's status
says so (error). The pipeline that publishes builds writes all three files.

Every two minutes, and at once when it is told what to follow, it reads `<line>/latest`. A newer
build is unpacked beside the one that runs and the site switched to it in one step; the one before
is kept, to go back to, and older ones are removed. Then `test/staging` runs from the build, with
`SITE_URL` set to the site, as a user that cannot read the target's tokens. Its exit decides the
commit's status: success, or failure. A build without `test/staging` is installed and says so.
The web server never follows a link inside a build.

**Waiting for an operator.** A target told to hold installs a newer build only once an operator
names it; until then the Stack manager shows it as waiting.

## How the Stack manager reaches it

Through its `stackCredential` (kind `ssh-user`, contract `static-target-configure/1`): an ssh key
for the user `stack-target`, whose line forces one command, `sudo -n
/var/lib/static-target/bin/configure`. It reads one JSON object on standard input, so no token is
ever on a command line:

| Action | Does |
|---|---|
| `set` | what to follow (repository, line, builds repository), the two tokens, hold or not |
| `install` | an operator's word: install this build |
| `show` | what it follows and where it stands; never a token |

The two tokens are a read token for the builds repository and a token that may set a commit's
status. The Stack manager makes both and hands them over; nobody sees them. On the target they are
in root's files alone, and each pass hands them to curl as header files, never on a command line,
which every user, a build's own test among them, could read.

## Files

| File | Is |
|---|---|
| `static-target.nix` | the VM: nginx on 8080, the follow timer, the users |
| `follow.sh`, `configure.sh` | put on the VM as `/var/lib/static-target/bin/follow` and `bin/configure` by `update.sh` |
| `stack-credential.sh` | the manager's key, issued and revoked by module-manager |
| `test.sh` | the live checks; `test-follow.sh` and `test-stack-credential.sh` run offline |
