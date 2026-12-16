import Foundation

/// The skills AI Studio comes with, in `SKILL.md` form: a name, when to use it, and the instructions. They come
/// after the user's and the project's own skills, so a skill of the same name in `~/.claude/skills` or a
/// repository replaces one of these; Agents → Rules, Skills & Templates → Skills can turn each off.
public enum BuiltInSkills {
    /// Where they show for people.
    public static let origin = "AI Studio"

    /// `UserDefaults` key: the names of the built-in skills the user turned off.
    public static let disabledKey = "DisabledBuiltInSkills"

    public static var disabled: Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: disabledKey) ?? [])
    }

    /// The built-in skills that are on.
    public static func enabled(disabled: Set<String> = disabled) -> [Skill] {
        all.filter { !disabled.contains($0.name) }
    }

    public static var all: [Skill] {
        texts.compactMap { text in
            let (name, description, body) = Skills.parse(text)
            guard let name else { return nil }
            return Skill(name: name, description: description ?? "", content: body, origin: origin)
        }
    }

    static let texts = [codeReview, debugging, writingTests, committing, resolvingConflicts, planning, writingSkills,
                        architectureReview, uiReview, deploying, breakingDownWork]

    static let codeReview = """
    ---
    name: code-review
    description: Review a diff, a branch or a pull request for bugs before it is merged. Use when asked to review, check or look over changes.
    ---
    The goal is the defects that would hurt if this change were merged: wrong behaviour, crashes, data loss, security holes, races, broken contracts with callers, and missing tests for new behaviour. Style is out of scope unless the user asks or the project's rules (AGENTS.md, CLAUDE.md, a style guide) say otherwise.

    Read the whole diff first, then the code around each change: the callers of a changed function, the other implementations of a changed protocol, the tests that cover it. A finding you can't point at in the code isn't a finding — check each one against the source before reporting it, and drop the ones that don't hold.

    For each finding give the file and line, what goes wrong and under which input or state, how sure you are (confirmed by reading the code, or plausible), and the smallest fix. Order them most severe first. Say plainly when you found nothing worth fixing; don't pad the list. Don't change the code unless you were asked to fix what you found.
    """

    static let debugging = """
    ---
    name: debugging
    description: Find and fix the cause of a bug, a crash, a failing test or wrong output. Use when something doesn't work and the reason isn't known yet.
    ---
    Done means the cause is known, fixed where it starts rather than where it shows, and the failure no longer happens in the way it was seen.

    Start by seeing it fail: run the failing test, the command or the request, and read the whole error and stack trace — the first error usually matters more than the last. When it can't be reproduced, say so and gather what would reproduce it (logs, versions, input) before changing code.

    Narrow it down with evidence rather than guesses: read the code on the failing path, add a log line or a breakpoint (AI Studio's debugger works for most languages), shrink the input, or bisect the history with git when it used to work. Keep a hypothesis only while the evidence supports it.

    Fix the cause, then add a test that fails without the fix where the project has tests, and run the tests around it. Report the cause, the fix and how you checked it; if you changed something only to work around a cause you couldn't fix, say so.
    """

    static let writingTests = """
    ---
    name: writing-tests
    description: Write or extend automated tests for code in the project. Use when asked for tests, or when a change needs tests to be trusted.
    ---
    Tests here are for catching regressions in behaviour the project relies on. Use the project's test framework, layout and helpers — read a few existing tests first and write new ones the same way.

    Test what the code does for its callers (inputs, outputs, effects, errors), not how it does it, so a refactor doesn't break them. Cover the normal case, the edges that matter (empty, missing, too big, concurrent, failing dependency), and for a bug the exact case that failed. Prefer real collaborators to mocks where they are fast and deterministic (a temporary folder, a real git repository, an in-memory database).

    Run the tests you wrote and the suite around them. A test that fails because the code is wrong is a finding to report, not a test to loosen: never weaken an assertion or skip a test to make a run pass.
    """

    static let committing = """
    ---
    name: committing
    description: Commit changes with git, and write commit messages and pull request descriptions. Use when asked to commit, push, or open a pull request.
    ---
    Look at what you are about to commit: `git status` and `git diff`. Commit only the changes that belong to the work — leave the user's unrelated edits alone, and stage files by name rather than everything at once. Never commit secrets (keys, tokens, .env files, credentials); stop and say so if the diff has one.

    Write the message in the repository's own style — read `git log` for it. Without one: a short summary line of what changed and why it matters, then a body when the why isn't obvious.

    Pushing, force-pushing, rewriting published history and opening pull requests reach other people: do them only when asked. Use `--force-with-lease`, never a plain force, and never on the main branch without an explicit yes. A pull request description says what changed, why, and how it was tested, for a reviewer who hasn't seen the work.
    """

    static let resolvingConflicts = """
    ---
    name: resolving-conflicts
    description: Resolve git merge, rebase or cherry-pick conflicts. Use when git stopped on conflicts or files contain <<<<<<< markers.
    ---
    The goal is a result that keeps what each side meant, not just one side's text.

    Find out what is going on: `git status` names the operation and the conflicted files. For each file, understand both changes before editing — `git log --oneline --left-right HEAD...MERGE_HEAD -- <file>` (or the commit being replayed in a rebase) and the base version `git show :1:<file>` tell why each side changed it. In a rebase "ours" is the branch being rebased onto and "theirs" is the commit being replayed.

    Edit each conflict so both intents survive; where they truly contradict, choose the one the task calls for and say why. Remove every marker, then build and run the tests that cover the files. Mark each settled file with `git add`. Leave continuing or aborting the operation to the user unless asked, and list the files you settled and any choice that dropped one side's change.
    """

    static let planning = """
    ---
    name: planning
    description: Plan a larger change before writing it — a feature, a migration, a refactor across many files. Use when the work is too big to start editing right away or the user asks for a plan.
    ---
    A plan is worth writing when the work spans several files or steps, or when a wrong first step is expensive. For a small change, just make it.

    Read enough of the code to know where the change goes and what depends on it. Then write a short plan: the goal and what done looks like (how it will be checked), the changes in the order they can be made and verified, what could go wrong, and the decisions that are the user's to make. Keep it to what someone needs to carry it out; skip what any engineer would do anyway.

    Ask only the questions whose answers change the plan, and give a recommendation with each. When the plan is agreed, carry it out step by step and say when reality differs from it.
    """

    static let writingSkills = """
    ---
    name: writing-skills
    description: Write a new skill (a SKILL.md) for AI Studio or Claude Code, or improve one. Use when asked to teach the agents a kind of work for next time.
    ---
    A skill is a folder with a SKILL.md: front matter with `name` (lowercase, hyphens) and `description`, then the instructions. Agents see only the name and description until they load it, so the description says what the skill does and when to use it, in the words a request would use.

    Put it in the project's `.claude/skills/<name>/SKILL.md` when it is about this project, or in `~/.claude/skills/<name>/` for every project. Write the body for a capable colleague: the goal and what done looks like, the facts they can't know (commands, paths, conventions, pitfalls), and why the rules exist — not a checklist of things any engineer would do. Keep it short; move long references into files beside it and say when to read them. Scripts that must run exactly as written go beside it too.
    """

    static let architectureReview = """
    ---
    name: architecture-review
    description: Judge a design or a change for how it fits the system — module boundaries, dependencies, data flow, failure modes — before or after it is built. Use when asked to review an architecture, a design proposal or a change that crosses modules.
    ---
    The question is whether the system will still be easy to change and hard to break after this. Read how the code is laid out now — the modules, who depends on whom, where state lives and how it moves — before judging the change against it; the project's rules (CLAUDE.md, AGENTS.md, an architecture document) say what it is meant to be.

    Look for: a dependency that points the wrong way or creates a cycle; logic in a layer that shouldn't know about it; state kept in two places that can disagree; a failure that isn't handled where it can happen (a timeout, a dropped connection, a partial write); concurrency without a clear owner; a public interface wider than its callers need; a new dependency or technology where an existing one would do.

    Look at the running thing, not only the code, when it has a face: open the app or the page and check that what the design promises is what a user gets. For each concern give where it is, what it will cost later and under which change, and the smallest correction. Separate what blocks the change from what can be done later. Say plainly when the design is sound.
    """

    static let uiReview = """
    ---
    name: ui-review
    description: Check a screen, a page or a UI change for layout, readability, consistency and accessibility, by looking at it running. Use when asked to review a design, a screen or a visual change.
    ---
    Judge what is on screen, not what the code suggests: run the app or open the page, and take a screenshot of each state that matters — empty, loading, full, an error, a long name, a narrow window, light and dark.

    Check, in this order: can a user tell what the screen is for and what to do next; is the most important thing the most visible; do the same things look and behave the same as elsewhere in the product (sizes, spacing, icons, wording); is text readable (size, contrast, nothing cut off that matters); can it be used by keyboard and by a screen reader (labels on icon-only buttons, focus order); does it follow the platform's conventions.

    Report each problem with a screenshot or the exact place, what a user would trip on, and a concrete fix (the size, the word, the control to use). Rank them by how much they get in the user's way. Say plainly when the screen works.
    """

    static let deploying = """
    ---
    name: deploying
    description: Ship a change to an environment — build, release, roll out, migrate — and confirm it works there, or roll it back. Use when asked to deploy, release, roll out, or to change infrastructure or configuration of a running system.
    ---
    Know where you are before touching anything: which environment (test, staging, production), which cluster, host or account, and what is running there now. Production needs the user's explicit yes for this change, every time; when the target isn't clearly named, ask.

    Prefer the project's own way of shipping (its pipeline, Makefile, Helm chart, Ansible playbook, the runbook in its docs) over commands of your own. Look at what a step will change before running it — a dry run, a diff, a plan — and keep the way back ready: the previous version, the rollback command, a backup before a migration that can't be undone.

    After it is out, check that it works where it runs: the rollout finished, the pods or services are healthy, the logs show no new errors, the endpoint answers as it should. Report what was deployed where, how it was checked, and anything left half done. When a step fails, stop, say what state things are in, and don't improvise fixes on a live system.
    """

    static let breakingDownWork = """
    ---
    name: breaking-down-work
    description: Split a task into steps for the team — who does what, in which order, and how each step is checked. Use when leading a task that needs more than one role or more than one change.
    ---
    Understand the task before splitting it: what done means for the user, what is already there, and what is unclear — ask about what you can't find out yourself before handing out work.

    Split along what can be checked: each step ends in something that can be seen to work (a test passing, a screen showing it, a deploy answering), small enough for one agent to finish in one go. Give each step to the role that fits it, with what it needs to know — the goal, where to look, how it will be checked — and what it must not touch. Order the steps by what depends on what; let independent ones run side by side.

    Follow the steps as they come back: read each result before starting what depends on it, send back what doesn't meet its check, and bring to the user what fails twice or what needs their decision. The task is done when its goal is met and checked, not when every step reported back.
    """
}
