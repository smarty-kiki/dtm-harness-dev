#!/usr/bin/env python3
"""写入 Orca Server 的 Claude 默认启动参数 / 环境变量 / 权限设置。

无头容器里没有 Orca 桌面 Settings → Agents 界面，直接改 profile-state.db 中
domain=settings 的文档（必须在 orca serve 停止时运行）。

退出码：
  0  配置已是最新（或 --apply 成功写入）
 10  --check 发现需要更新
  1  出错（DB 不存在 / 读写失败等）
"""

import argparse
import hashlib
import json
import os
import shlex
import sqlite3
import sys
import time
from pathlib import Path

DEFAULT_PROMPT_FILE = "/tmp/append_system_prompt.md"
PASSTHROUGH_ENV_KEYS = [
    "HOME",
    "SHELL",
    "CLAUDE_CONFIG_DIR",
    "PRJ_HOME",
    "HTTP_PORT",
    "TIMEZONE",
    "ENV",
    "ENABLED_COMPONENTS",
]
FIXED_CLAUDE_ENV = {
    "CLAUDE_CODE_DISABLE_EXPLORE_PLAN_AGENTS": "1",
    "CLAUDE_CODE_DISABLE_WORKFLOWS": "1",
    "CLAUDE_AUTOCOMPACT_PCT_OVERRIDE": "50",
    "CLAUDE_CODE_AUTO_COMPACT_WINDOW": "1000000",
}


def find_profile_db(home: str) -> Path:
    xdg_config_home = os.environ.get("XDG_CONFIG_HOME")
    root = Path(xdg_config_home) / "orca" if xdg_config_home else Path(home) / ".config" / "orca"
    profile_ids = []
    try:
        index = json.loads((root / "orca-profile-index.json").read_text(encoding="utf-8"))
        active = index.get("activeProfileId")
        if isinstance(active, str) and active:
            profile_ids.append(active)
    except (OSError, ValueError):
        pass
    profile_ids.append("local-default")
    for profile_id in profile_ids:
        candidate = root / "profiles" / profile_id / "profile-state.db"
        if candidate.exists():
            return candidate
    profiles_dir = root / "profiles"
    if profiles_dir.is_dir():
        for candidate in sorted(profiles_dir.glob("*/profile-state.db")):
            return candidate
    return root / "profiles" / "local-default" / "profile-state.db"


def build_desired(prompt_file: str):
    args = (
        "--permission-mode acceptEdits "
        "--allowedTools Read,Write,Edit,Bash,Git,Npm,Pip,Rm,Grep,Glob "
        f"--append-system-prompt-file {shlex.quote(prompt_file)}"
    )
    env = dict(FIXED_CLAUDE_ENV)
    for key in PASSTHROUGH_ENV_KEYS:
        value = os.environ.get(key, "")
        if value:
            env[key] = value
    return args, env


def load_settings(conn: sqlite3.Connection):
    row = conn.execute(
        "SELECT payload, domain_version, revision, updated_at, content_hash "
        "FROM profile_state_documents WHERE domain = 'settings'"
    ).fetchone()
    if row is None:
        raise RuntimeError("profile-state.db 中没有 settings 文档（Orca 可能还没初始化完成）")
    settings = json.loads(row[0])
    if not isinstance(settings, dict):
        raise RuntimeError("settings 文档不是 JSON 对象")
    return settings, row


def apply_desired(settings: dict, args: str, env: dict) -> bool:
    changed = False

    permission_overrides = settings.get("agentPermissionOverrides")
    if not isinstance(permission_overrides, dict):
        permission_overrides = {}
    if permission_overrides.get("claude") != "accept-edits":
        permission_overrides = {**permission_overrides, "claude": "accept-edits"}
        settings["agentPermissionOverrides"] = permission_overrides
        changed = True

    default_args = settings.get("agentDefaultArgs")
    if not isinstance(default_args, dict):
        default_args = {}
    if default_args.get("claude") != args:
        default_args = {**default_args, "claude": args}
        settings["agentDefaultArgs"] = default_args
        changed = True

    default_env = settings.get("agentDefaultEnv")
    if not isinstance(default_env, dict):
        default_env = {}
    if default_env.get("claude") != env:
        default_env = {**default_env, "claude": env}
        settings["agentDefaultEnv"] = default_env
        changed = True

    return changed


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--check", action="store_true", help="只检查是否已最新")
    parser.add_argument("--apply", action="store_true", help="写入需要的配置")
    parser.add_argument("--prompt-file", default=os.environ.get("ORCA_CLAUDE_PROMPT_FILE", DEFAULT_PROMPT_FILE))
    parser.add_argument("--db", default=None)
    opts = parser.parse_args()
    if opts.check == opts.apply:
        parser.error("必须且只能指定 --check 或 --apply")

    home = os.environ.get("HOME") or "/root"
    db_path = Path(opts.db) if opts.db else find_profile_db(home)
    if not db_path.exists():
        print(f"orca_prepare_profile: profile DB 不存在: {db_path}", file=sys.stderr)
        return 1

    args, env = build_desired(opts.prompt_file)

    try:
        conn = sqlite3.connect(str(db_path), timeout=10)
        try:
            settings, row = load_settings(conn)
            changed = apply_desired(settings, args, env)
            if not changed:
                print(f"orca_prepare_profile: 配置已是最新 ({db_path})")
                return 0
            if opts.check:
                print(f"orca_prepare_profile: 需要更新配置 ({db_path})")
                return 10

            payload = json.dumps(settings, ensure_ascii=False, separators=(",", ":"))
            content_hash = hashlib.sha256(payload.encode("utf-8")).hexdigest()
            meta_row = conn.execute(
                "SELECT value FROM profile_state_meta WHERE key = 'revision'"
            ).fetchone()
            if meta_row is None:
                raise RuntimeError("profile_state_meta 缺少 revision")
            new_revision = int(meta_row[0]) + 1
            now_ms = int(time.time() * 1000)
            with conn:
                conn.execute(
                    "UPDATE profile_state_documents SET payload = ?, revision = ?, updated_at = ?, content_hash = ? "
                    "WHERE domain = 'settings'",
                    (payload, new_revision, now_ms, content_hash),
                )
                conn.execute(
                    "UPDATE profile_state_meta SET value = ? WHERE key = 'revision'",
                    (str(new_revision),),
                )
            try:
                conn.execute("PRAGMA wal_checkpoint(TRUNCATE)")
            except sqlite3.Error:
                pass
            print(f"orca_prepare_profile: 已写入配置 revision={new_revision} ({db_path})")
            return 0
        finally:
            conn.close()
    except Exception as exc:  # noqa: BLE001
        print(f"orca_prepare_profile: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
