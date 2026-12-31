#!/usr/bin/env python3
"""Declarative upstream updates, driven by a per-package update.toml.

Packages with a git track opt in through `packages/<name>/update.toml`.
The CLI plans and applies updates for `on_update = "pull-request"`. Git
tracks with `issue` or `none` and packages owned by AUR, dedicated workflows
or manual maintenance are outside the PR updater's scope.

    track = "git-tag"          # git-tag | git-tag-pin | git-commit | git-vcs
    git   = "https://github.com/user/repo"
    tag_pattern = "^v(\\d+\\.\\d+\\.\\d+)$"   # git-tag only
    on_update = "pull-request"               # pull-request | issue | none

What each track does when its upstream moves:

  git-tag     a new tag matching tag_pattern exists  -> pkgver=<tag>, pkgrel=1
  git-tag-pin the newest tag's commit differs from _commit
                                                     -> _commit=<sha of tag>, pkgrel+1
              (the tag marks a release of the whole upstream repository, not
              this package, so pkgver is left alone -- use it when several
              packages share one repository and carry their own versions)
  git-commit  upstream HEAD differs from _commit      -> _commit=<sha>, pkgrel+1
  git-vcs     upstream HEAD differs from the built rev -> pkgrel+1 (pkgver() re-derives)

The script never edits the working tree by itself: it computes the change and,
with --apply, rewrites PKGBUILD (+ regenerates .SRCINFO via makepkg) in place.
The workflow runs it inside a fresh branch so the change arrives as a pull
request, not a silent commit.

It reuses scripts/bot/pins.py for git probing and scripts/lib/pkgrel-policy.sh
for pkgrel arithmetic, so a bump here obeys the same policy every other entry
point does.

Exit status: 0 when every declared package is current, 10 when at least one
has an available update (a normal "please open a PR" signal), 2 when the check
could not run -- a probe failure is never "no update".
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
import tomllib
from dataclasses import dataclass, field
from datetime import datetime, timedelta
from pathlib import Path
from zoneinfo import ZoneInfo

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))

from bot import declaration as decl  # noqa: E402
from bot import pins  # noqa: E402

UPDATE_FILENAME = decl.UPDATE_FILENAME
TRACKS = decl.GIT_TRACKS
ON_UPDATE = decl.ON_UPDATE

#: Exit code meaning "there is at least one update to carry".
HAS_UPDATE = 10
FAILED = 2

#: How long after a scheduled occurrence a package still counts as due.
#: GitHub delivers scheduled events late by an unbounded amount: the three
#: recorded runs of upstream-bot.yml here started 45 minutes, 1h33m and 9h34m
#: after their cron slot. An exact-minute match therefore selected nothing on
#: every real run, so the bot never opened a pull request on its own. With a
#: window this wide the default twice-daily schedule is due on both runs, which
#: is what the workflow header documents; a package that wants a quieter
#: cadence sets its own [schedule] and is still probed once per slot.
DUE_GRACE_MINUTES = 720


@dataclass(frozen=True)
class UpdateSpec:
    package: str
    directory: Path
    track: str
    git: str
    tag_pattern: str = ""
    pkgver_from: str = "strip_v"
    on_update: str = "pull-request"
    schedule_cron: str = decl.DEFAULT_SCHEDULE
    schedule_timezone: str = decl.DEFAULT_TIMEZONE


@dataclass
class Plan:
    package: str
    track: str
    available: bool
    old: str = ""
    new: str = ""
    detail: str = ""
    #: Human label for the new revision (a tag name); falls back to the hash.
    ref: str = ""
    error: str = ""
    edits: list[tuple[str, str]] = field(default_factory=list)  # (field, new-value)
    directory: Path = field(default_factory=lambda: ROOT)


def _cron_matches(field_text: str, value: int, minimum: int, maximum: int) -> bool:
    allowed: set[int] = set()
    for item in field_text.split(","):
        base, slash, step_text = item.partition("/")
        step = int(step_text) if slash else 1
        if base == "*":
            start, end = minimum, maximum
        elif "-" in base:
            start, end = map(int, base.split("-", 1))
        else:
            start = end = int(base)
        allowed.update(range(start, end + 1, step))
    return value in allowed


def _cron_matches_instant(spec: UpdateSpec, instant: datetime) -> bool:
    """Does `instant` hit the spec's cron exactly, in the spec's timezone?"""
    local = instant.astimezone(ZoneInfo(spec.schedule_timezone))
    minute, hour, day, month, weekday = spec.schedule_cron.split()
    cron_weekday = (local.weekday() + 1) % 7
    day_matches = _cron_matches(day, local.day, 1, 31)
    weekday_matches = _cron_matches(weekday, cron_weekday, 0, 7) or (
        cron_weekday == 0 and _cron_matches(weekday, 7, 0, 7)
    )
    if day != "*" and weekday != "*":
        calendar_matches = day_matches or weekday_matches
    else:
        calendar_matches = day_matches and weekday_matches
    return (
        _cron_matches(minute, local.minute, 0, 59)
        and _cron_matches(hour, local.hour, 0, 23)
        and _cron_matches(month, local.month, 1, 12)
        and calendar_matches
    )


def schedule_due(spec: UpdateSpec, now: datetime) -> bool:
    """Is `now` inside a scheduled window for this package?

    GitHub's scheduled events are routinely late -- observed delays on this
    repository run from 45 minutes to well over an hour, and the queueing
    delay is not bounded. Matching the cron minute exactly therefore made
    --due-only select nothing on every run: the workflow fires at 04:00Z and
    16:00Z, the package default is 00:00/12:00 Asia/Shanghai, and the job
    starts tens of minutes later. A package now counts as due for
    DUE_GRACE after each occurrence; probing a package twice is harmless,
    never probing it is not.
    """
    for offset in range(DUE_GRACE_MINUTES + 1):
        if _cron_matches_instant(spec, now - timedelta(minutes=offset)):
            return True
    return False


def read_specs(root: Path, only: set[str] | None = None, *,
               action: str | None = None, due_only: bool = False,
               now: datetime | None = None) -> tuple[list[UpdateSpec], list[str]]:
    """Read git update specs and optionally select action/due packages."""
    specs: list[UpdateSpec] = []
    errors: list[str] = []
    present: set[str] = set()
    for directory in decl.package_dirs(root):
        path = directory / UPDATE_FILENAME
        if not path.is_file():
            continue
        name = directory.name
        if only is not None and name not in only:
            continue
        present.add(name)
        try:
            data = tomllib.loads(path.read_text(encoding="utf-8"))
        except (OSError, UnicodeError, tomllib.TOMLDecodeError) as exc:
            errors.append(f"{name}: cannot read {UPDATE_FILENAME}: {exc}")
            continue
        track = str(data.get("track", "")).strip()
        if track not in decl.UPDATE_TRACKS:
            errors.append(f"{name}: track must be one of {', '.join(decl.UPDATE_TRACKS)} (got {track!r})")
            continue
        if track not in TRACKS:
            continue
        git = data.get("git", "")
        if not isinstance(git, str) or not git.strip():
            errors.append(f"{name}: update.toml has no git URL")
            continue
        on_update = data.get("on_update", "pull-request")
        if isinstance(on_update, str):
            on_update = on_update.strip() or "pull-request"
        if on_update not in ON_UPDATE:
            errors.append(f"{name}: on_update must be one of {', '.join(ON_UPDATE)} (got {on_update!r})")
            continue
        if action is not None and on_update != action:
            continue
        schedule = data.get("schedule")
        if schedule is None:
            schedule = {}
        if not isinstance(schedule, dict):
            errors.append(f"{name}: schedule must be a table")
            continue
        cron, timezone, schedule_errors = decl.validate_schedule(
            schedule.get("cron", decl.DEFAULT_SCHEDULE),
            schedule.get("timezone", decl.DEFAULT_TIMEZONE), path,
        )
        if schedule_errors:
            errors.extend(f"{name}: {error}" for error in schedule_errors)
            continue
        spec = UpdateSpec(
            package=name, directory=directory, track=track, git=git.strip(),
            tag_pattern=str(data.get("tag_pattern", "")).strip(),
            pkgver_from=str(data.get("pkgver_from", "strip_v")).strip() or "strip_v",
            on_update=on_update, schedule_cron=cron, schedule_timezone=timezone,
        )
        if not due_only or schedule_due(spec, now or datetime.now(ZoneInfo("UTC"))):
            specs.append(spec)
    if only is not None:
        for missing in sorted(only - present):
            errors.append(f"{missing}: no {UPDATE_FILENAME}")
    return specs, errors


def apply_version_function(raw: str, function: str) -> str:
    """Turn an upstream tag into a pkgver using a named, non-executable rule.

    The function language is deliberately a closed set: a config file must not
    be able to run code.  Unknown names are an error the caller reports, never
    a silent passthrough.
    """
    name, _, arg = function.partition(":")
    name = name.strip()
    if name in ("", "identity"):
        return raw
    if name == "strip_v":
        return re.sub(r"^v", "", raw)
    if name == "date_version":
        # 2026-11-22 / 20261122 / v2026.11.22 -> 2026.11.22
        digits = re.sub(r"\D", "", raw)
        if len(digits) >= 8:
            return f"{digits[0:4]}.{digits[4:6]}.{digits[6:8]}"
        return raw
    if name == "regex_extract":
        match = re.search(arg, raw)
        if match is None:
            raise ValueError(f"regex_extract:{arg} did not match {raw!r}")
        return match.group(1) if match.groups() else match.group(0)
    raise ValueError(f"unknown pkgver_from function {name!r}")


def _select_tag(tags: list[str], pattern: str) -> str | None:
    if pattern:
        regex = re.compile(pattern)
        candidates = [tag for tag in tags if regex.match(tag)]
    else:
        candidates = list(tags)
    if not candidates:
        return None
    # Delegate ordering to sort -V so it matches how the repo already picks tags.
    ordered = subprocess.run(
        ["sort", "-V"], input="\n".join(candidates), capture_output=True, text=True,
    )
    lines = [line for line in ordered.stdout.splitlines() if line]
    return lines[-1] if lines else candidates[-1]


def git_remote_tags(url: str, timeout: int = 60) -> list[str] | None:
    try:
        result = subprocess.run(
            ["git", "ls-remote", "--tags", "--refs", url],
            capture_output=True, text=True, timeout=timeout,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if result.returncode != 0:
        return None
    tags = []
    for line in result.stdout.splitlines():
        _sha, _, ref = line.partition("\t")
        ref = ref.strip()
        if ref.startswith("refs/tags/"):
            tags.append(ref[len("refs/tags/"):])
    return tags


def git_remote_tag_commit(url: str, tag: str, timeout: int = 60) -> str | None:
    """The commit a tag points at, peeled through an annotated tag object."""
    try:
        result = subprocess.run(
            ["git", "ls-remote", url, f"refs/tags/{tag}", f"refs/tags/{tag}^{{}}"],
            capture_output=True, text=True, timeout=timeout,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if result.returncode != 0:
        return None
    direct = peeled = None
    for line in result.stdout.splitlines():
        sha, _, ref = line.partition("\t")
        if ref.strip() == f"refs/tags/{tag}^{{}}":
            peeled = sha
        elif ref.strip() == f"refs/tags/{tag}":
            direct = sha
    # An annotated tag lists the tag object first and its commit under ^{}.
    return peeled or direct


def _pkgrel_next(rel: str) -> str | None:
    """Same arithmetic as scripts/lib/pkgrel-policy.sh pkgrel_policy_next."""
    if re.fullmatch(r"[0-9]+", rel):
        return str(int(rel) + 1)
    if re.fullmatch(r"[0-9]+\.[0-9]+", rel):
        whole, frac = rel.split(".")
        return f"{whole}.{int(frac) + 1}"
    return None


def plan_package(spec: UpdateSpec) -> Plan:
    directory = spec.directory
    if spec.track == "git-tag":
        tags = git_remote_tags(spec.git)
        if tags is None:
            return Plan(spec.package, spec.track, False, error="upstream tags could not be read")
        tag = _select_tag(tags, spec.tag_pattern)
        if tag is None:
            return Plan(spec.package, spec.track, False, detail="no tag matches the pattern")
        try:
            new_pkgver = apply_version_function(tag, spec.pkgver_from)
        except ValueError as exc:
            return Plan(spec.package, spec.track, False, error=str(exc))
        current = decl.pkgver_from_pkgbuild(directory / "PKGBUILD") or ""
        if current == new_pkgver:
            return Plan(spec.package, spec.track, False, old=current, new=new_pkgver,
                        detail="already at the newest tag")
        return Plan(spec.package, spec.track, True, old=current, new=new_pkgver,
                    edits=[("pkgver", new_pkgver), ("pkgrel", "1")], directory=directory)

    if spec.track == "git-tag-pin":
        tags = git_remote_tags(spec.git)
        if tags is None:
            return Plan(spec.package, spec.track, False, error="upstream tags could not be read")
        tag = _select_tag(tags, spec.tag_pattern)
        if tag is None:
            return Plan(spec.package, spec.track, False, detail="no tag matches the pattern")
        sha = git_remote_tag_commit(spec.git, tag)
        if sha is None:
            return Plan(spec.package, spec.track, False, error=f"commit of tag {tag} could not be read")
        current = decl.read_pkgbuild_variable(directory, "_commit") or "HEAD"
        if current == sha:
            return Plan(spec.package, spec.track, False, old=current, new=sha, ref=tag,
                        detail=f"pinned to {tag}")
        rel = decl.pkgrel_from_pkgbuild(directory / "PKGBUILD") or "1"
        next_rel = _pkgrel_next(rel)
        if next_rel is None:
            return Plan(spec.package, spec.track, False, error=f"unsupported pkgrel {rel!r}")
        return Plan(spec.package, spec.track, True, old=current, new=sha, ref=tag,
                    edits=[("_commit", sha), ("pkgrel", next_rel)], directory=directory)

    if spec.track == "git-commit":
        upstream = pins.git_remote_head(spec.git)
        if upstream is None:
            return Plan(spec.package, spec.track, False, error="upstream HEAD could not be read")
        current = decl.read_pkgbuild_variable(directory, "_commit") or "HEAD"
        if current == upstream:
            return Plan(spec.package, spec.track, False, old=current, new=upstream,
                        detail="pin is current")
        rel = decl.pkgrel_from_pkgbuild(directory / "PKGBUILD") or "1"
        next_rel = _pkgrel_next(rel)
        if next_rel is None:
            return Plan(spec.package, spec.track, False, error=f"unsupported pkgrel {rel!r}")
        return Plan(spec.package, spec.track, True, old=current, new=upstream,
                    edits=[("_commit", upstream), ("pkgrel", next_rel)], directory=directory)

    # git-vcs: pkgver() re-derives from HEAD, so only pkgrel needs to move.
    upstream = pins.git_remote_head(spec.git)
    if upstream is None:
        return Plan(spec.package, spec.track, False, error="upstream HEAD could not be read")
    built = _built_revision(directory)
    if built is not None and built.startswith(upstream[:7]):
        return Plan(spec.package, spec.track, False, old=built, new=upstream,
                    detail="already built from upstream HEAD")
    rel = decl.pkgrel_from_pkgbuild(directory / "PKGBUILD") or "1"
    next_rel = _pkgrel_next(rel)
    if next_rel is None:
        return Plan(spec.package, spec.track, False, error=f"unsupported pkgrel {rel!r}")
    return Plan(spec.package, spec.track, True, old=built or "", new=upstream,
                edits=[("pkgrel", next_rel)], directory=directory)


def _built_revision(directory: Path) -> str | None:
    """The short hash currently baked into a vcs package's pkgver (rNN.abc1234)."""
    pkgver = decl.pkgver_from_pkgbuild(directory / "PKGBUILD")
    if not pkgver:
        return None
    match = re.search(r"\.([0-9a-f]{7,})$", pkgver)
    return match.group(1) if match else None


def render_plan(plans: list[Plan], errors: list[str]) -> str:
    updates = [p for p in plans if p.available]
    failed = [p for p in plans if p.error]
    lines: list[str] = []
    if updates:
        lines.append(f"## {len(updates)} update(s) available")
        lines.append("")
        lines.append("| package | track | current | new |")
        lines.append("| --- | --- | --- | --- |")
        for plan in updates:
            shown = f"{plan.ref} (`{plan.new[:12]}`)" if plan.ref else f"`{plan.new}`"
            lines.append(f"| {plan.package} | {plan.track} | `{plan.old}` | {shown} |")
        lines.append("")
    if failed:
        lines.append(f"## {len(failed)} probe failure(s)")
        lines.append("")
        for plan in failed:
            lines.append(f"- {plan.package}: {plan.error}")
        lines.append("")
    if not updates and not failed and not errors:
        lines.append("Every eligible package is current." if plans
                     else "No packages are eligible for pull-request updates.")
        lines.append("")
    if errors:
        lines.append(f"## {len(errors)} declaration error(s)")
        lines.append("")
        for error in errors:
            lines.append(f"- {error}")
        lines.append("")
    lines.append(f"SUMMARY specs={len(plans)} updates={len(updates)} "
                 f"failures={len(failed)} errors={len(errors)}")
    return "\n".join(lines)


def apply_plan(plan: Plan) -> list[str]:
    """Write the plan's edits into PKGBUILD and regenerate .SRCINFO. Returns errors."""
    pkgbuild = plan.directory / "PKGBUILD"
    text = pkgbuild.read_text(encoding="utf-8")
    original = text
    for field_name, new_value in plan.edits:
        if field_name == "_commit":
            text = re.sub(r"(?m)^_commit=.*$", f"_commit={new_value}", text, count=1)
        elif field_name == "pkgver":
            text = re.sub(r"(?m)^pkgver=.*$", f"pkgver={new_value}", text, count=1)
        elif field_name == "pkgrel":
            text = re.sub(r"(?m)^pkgrel=.*$", f"pkgrel={new_value}", text, count=1)
    if text == original:
        return [f"{plan.package}: no PKGBUILD line changed (edits {plan.edits})"]
    pkgbuild.write_text(text, encoding="utf-8")
    return regenerate_srcinfo(plan.directory, plan.edits, old_commit=plan.old)


def patch_srcinfo(text: str, edits: list[tuple[str, str]], old_commit: str = "") -> str:
    """Apply the same edits to an existing .SRCINFO without running makepkg.

    The hosted Ubuntu runner has no makepkg, and these edits only ever touch
    three things that .SRCINFO repeats verbatim: ``pkgver``, ``pkgrel`` and the
    ``#commit=`` fragment of the git source.  Anything else (a new dependency,
    a renamed source) changes more than this function knows about, which is why
    ``regenerate_srcinfo`` prefers makepkg whenever it is installed and
    ``tests/test_bot_update.py`` checks that both paths agree.
    """
    for field_name, new_value in edits:
        if field_name == "pkgver":
            previous = re.search(r"(?m)^\tpkgver = (.+)$", text)
            text, count = re.subn(r"(?m)^(\tpkgver = ).*$",
                                  lambda m, v=new_value: m.group(1) + v, text, count=1)
            if count != 1:
                raise ValueError(".SRCINFO has no pkgver line to update")
            if previous and previous.group(1) != new_value:
                old_version = previous.group(1)
                lines = []
                for line in text.splitlines(keepends=True):
                    if line.startswith("\tsource = ") and old_version in line:
                        line = line.replace(old_version, new_value)
                    lines.append(line)
                text = "".join(lines)
        elif field_name == "pkgrel":
            text, count = re.subn(rf"(?m)^(\tpkgrel = ).*$",
                                  lambda m, v=new_value: m.group(1) + v, text, count=1)
            if count != 1:
                raise ValueError(".SRCINFO has no pkgrel line to update")
        elif field_name == "_commit":
            # `source = name::git+URL#commit=<old>`; the old value is whatever the
            # PKGBUILD pinned before (HEAD for a floating pin).
            pattern = rf"(?m)^(\tsource = .*#commit=){re.escape(old_commit)}$"
            text, count = re.subn(pattern, lambda m, v=new_value: m.group(1) + v, text)
            if count == 0:
                raise ValueError(f".SRCINFO has no source pinned to #commit={old_commit}")
    return text


def regenerate_srcinfo(directory: Path, edits: list[tuple[str, str]] | None = None,
                       old_commit: str = "") -> list[str]:
    if not (directory / ".SRCINFO").is_file():
        return []
    if not _have("makepkg"):
        if edits is None:
            return [f"{directory.name}: makepkg not available to regenerate .SRCINFO"]
        try:
            patched = patch_srcinfo((directory / ".SRCINFO").read_text(encoding="utf-8"),
                                    edits, old_commit)
        except ValueError as error:
            return [f"{directory.name}: {error}"]
        (directory / ".SRCINFO").write_text(patched, encoding="utf-8")
        return []
    result = subprocess.run(
        ["makepkg", "--printsrcinfo"],
        cwd=directory, capture_output=True, text=True,
        env={**_env(), "BUILDDIR": str(directory), "SRCDEST": str(directory),
             "PKGDEST": str(directory), "LOGDEST": str(directory)},
    )
    if result.returncode != 0:
        return [f"{directory.name}: makepkg --printsrcinfo failed: {result.stderr.strip()}"]
    (directory / ".SRCINFO").write_text(result.stdout, encoding="utf-8")
    return []


def _have(tool: str) -> bool:
    import shutil
    return shutil.which(tool) is not None


def _env() -> dict[str, str]:
    import os
    return dict(os.environ)


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=ROOT)
    parser.add_argument("--package", action="append", default=None, metavar="NAME")
    parser.add_argument("--due-only", action="store_true",
                        help="probe only packages whose schedule matches the current time")
    parser.add_argument("--report", type=Path, default=None)
    parser.add_argument("--json", type=Path, default=None)
    parser.add_argument("--apply", action="store_true",
                        help="write the edits into PKGBUILD/.SRCINFO")
    args = parser.parse_args(argv)

    only = set(args.package) if args.package else None
    specs, errors = read_specs(args.root, only, action="pull-request", due_only=args.due_only)
    plans = [plan_package(spec) for spec in specs]
    report = render_plan(plans, errors)

    if args.report:
        args.report.parent.mkdir(parents=True, exist_ok=True)
        args.report.write_text(report + "\n", encoding="utf-8")
    print(report)

    if args.json:
        args.json.parent.mkdir(parents=True, exist_ok=True)
        args.json.write_text(json.dumps({
            "plans": [plan.__dict__ for plan in plans],
            "errors": errors,
        }, indent=2, default=str) + "\n", encoding="utf-8")

    apply_errors: list[str] = []
    if args.apply:
        for plan in plans:
            if plan.available:
                apply_errors.extend(apply_plan(plan))
        for error in apply_errors:
            print(f"apply: {error}", file=sys.stderr)

    if errors or any(plan.error for plan in plans) or apply_errors:
        return FAILED
    if any(plan.available for plan in plans):
        return HAS_UPDATE
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
