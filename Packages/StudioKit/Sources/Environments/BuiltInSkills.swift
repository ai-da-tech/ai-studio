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

    static let texts = [codeReview, debugging, writingTests, committing, resolvingConflicts, planning, writingSkills]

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
}
