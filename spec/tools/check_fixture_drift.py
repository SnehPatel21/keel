# Compares a regenerated conformance fixture against the committed one.
#
# The specs say adding a case is a normal change, while changing an existing
# expectation is a version bump. A plain `git diff --quiet` cannot tell those
# apart and flags both, which trains people to ignore it -- so this compares
# case by case instead.
#
# Exit 0 = fine (identical, or only additions)
# Exit 1 = an existing expectation changed, or a case disappeared

import json, subprocess, sys, io, os


def committed(path):
    """The fixture as of HEAD, or None if it has never been committed."""
    try:
        blob = subprocess.run(
            ["git", "show", "HEAD:" + path],
            capture_output=True, check=True,
        ).stdout.decode("utf-8")
        return json.loads(blob)
    except (subprocess.CalledProcessError, ValueError):
        return None


def working(path):
    with io.open(path, encoding="utf-8") as f:
        return json.load(f)


def case_key(c):
    return c["name"]


def case_expectation(c):
    """Everything about a case that an implementation is held to."""
    return {k: v for k, v in c.items() if k != "name"}


def compare(path):
    old = committed(path)
    if old is None:
        print("  %s: not yet committed, nothing to compare" % path)
        return 0

    new = working(path)
    old_cases = {case_key(c): case_expectation(c) for c in old["cases"]}
    new_cases = {case_key(c): case_expectation(c) for c in new["cases"]}

    removed = sorted(set(old_cases) - set(new_cases))
    added = sorted(set(new_cases) - set(old_cases))
    changed = sorted(
        n for n in set(old_cases) & set(new_cases) if old_cases[n] != new_cases[n]
    )

    # A version bump legitimately changes expectations wholesale.
    #
    # digestVersion is tested first because the audit digest fixture ALSO
    # carries a kcfVersion -- it embeds KCF for the jsonb columns -- and a
    # digest format change must not be read as an unversioned expectation
    # change just because KCF stayed at 1.
    if "digestVersion" in new:
        version_field = "digestVersion"
    elif "kcfVersion" in new:
        version_field = "kcfVersion"
    else:
        version_field = "exprVersion"
    version_bumped = old.get(version_field) != new.get(version_field)

    problems = 0

    if added:
        print("  %s: +%d new case(s) - fine: %s"
              % (path, len(added), ", ".join(added[:6]) + ("..." if len(added) > 6 else "")))

    if removed:
        print("  %s: %d case(s) REMOVED: %s" % (path, len(removed), ", ".join(removed)))
        print("    A conformance case is a published contract. Removing one means an "
              "implementation is no longer held to something it used to guarantee.")
        problems += 1

    if changed:
        if version_bumped:
            print("  %s: %d expectation(s) changed under a %s bump - fine"
                  % (path, len(changed), version_field))
        else:
            print("  %s: %d EXPECTATION(S) CHANGED: %s"
                  % (path, len(changed), ", ".join(changed)))
            print("    Records signed under the current version must keep verifying. "
                  "Changing an expectation requires bumping %s and keeping the old "
                  "behaviour available." % version_field)
            problems += 1

    if not (added or removed or changed):
        print("  %s: unchanged" % path)

    return problems


def main():
    root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    os.chdir(root)
    problems = 0
    for p in ["spec/canon-conformance.json",
              "spec/expr-conformance.json",
              "spec/audit-digest-conformance.json"]:
        problems += compare(p)
    if problems:
        print("\nFIXTURE DRIFT: %d problem(s)." % problems)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
