#!/usr/bin/env python3
"""terraform show -json <plan> 결과를 stdin으로 받아, 허용 목록 밖의 변경이 있으면 실패(exit 1).

사용 예:
  terraform show -json plan | python3 tf_guard.py \
    --delete '^module\\.redis\\.' \
    --update '^module\\.kubernetes_vms\\.azurerm_linux_virtual_machine\\.control$=size' \
    --replace '^module\\.kubernetes_vms\\.azurerm_linux_virtual_machine\\.worker$' \
    --tag-only '^module\\.keyvault\\.azurerm_key_vault_secret\\.app'
  --update 의 '=' 뒤는 바뀌어도 되는 속성 목록(쉼표 구분, '*'는 전부)
"""
import argparse
import json
import re
import sys

p = argparse.ArgumentParser()
p.add_argument("--delete", action="append", default=[])
p.add_argument("--update", action="append", default=[])
p.add_argument("--replace", action="append", default=[])
p.add_argument("--tag-only", action="append", default=[])
p.add_argument("--expect-changes", type=int, default=None, help="허용된 변경 개수가 정확히 이 값이어야 함")
args = p.parse_args()

updates = []
for u in args.update:
    pat, _, attrs = u.partition("=")
    updates.append((pat, set(a for a in attrs.split(",") if a) or {"*"}))


def changed_attrs(rc):
    b = rc["change"].get("before") or {}
    a = rc["change"].get("after") or {}
    unknown = rc["change"].get("after_unknown") or {}
    keys = set(b) | set(a) | set(unknown)
    return sorted(k for k in keys if b.get(k) != a.get(k) or unknown.get(k) is True)


plan = json.load(sys.stdin)
ok, bad = [], []
for rc in plan.get("resource_changes", []):
    addr, acts = rc["address"], rc["change"]["actions"]
    if acts in (["no-op"], ["read"]):
        continue
    if acts == ["delete"] and any(re.search(x, addr) for x in args.delete):
        ok.append("삭제  " + addr)
        continue
    if sorted(acts) == ["create", "delete"] and any(re.search(x, addr) for x in args.replace):
        ok.append("교체  " + addr)
        continue
    if acts == ["update"]:
        diff = changed_attrs(rc)
        hit = [attrs for pat, attrs in updates if re.search(pat, addr)]
        if hit and ("*" in hit[0] or set(diff) <= hit[0]):
            ok.append("변경  {} ({})".format(addr, ", ".join(diff)))
            continue
        if any(re.search(x, addr) for x in args.tag_only) and set(diff) <= {"tags"}:
            ok.append("태그  " + addr)
            continue
        bad.append("{} {} (바뀌는 속성: {})".format(acts, addr, ", ".join(diff)))
        continue
    bad.append("{} {}".format(acts, addr))

for line in ok:
    print("  ✔ " + line)
if bad:
    print("\n허용 목록 밖의 변경 → 중단")
    for line in bad:
        print("  ✘ " + line)
    if any("postgresql" in x for x in bad):
        print("  Postgres 변경: TF_VAR_postgres_admin_password가 실제 값인지 확인")
    sys.exit(1)
if args.expect_changes is not None and len(ok) != args.expect_changes:
    print("\n예상 변경 {}개, 실제 {}개 → 중단".format(args.expect_changes, len(ok)))
    sys.exit(1)
if not ok:
    print("  변경 없음")
print("검사 통과")
