#!/usr/bin/env bash
# 비용 확인: 최근 N일 리소스별 일평균 비용(원) (읽기 전용)
# 사용: ./04-cost-check.sh [일수, 기본 7]
source "$(dirname "$0")/_common.sh"
DAYS="${1:-7}"
SUB=$(az account show --query id -o tsv)
FROM=$(python3 -c "import datetime as d;print((d.date.today()-d.timedelta(days=$DAYS)).isoformat())")
TO=$(python3 -c "import datetime as d;print((d.date.today()-d.timedelta(days=1)).isoformat())")
for _ in 1 2 3 4; do
  OUT=$(az rest --method post --url "https://management.azure.com/subscriptions/$SUB/providers/Microsoft.CostManagement/query?api-version=2023-11-01" \
    --body "{\"type\":\"ActualCost\",\"timeframe\":\"Custom\",\"timePeriod\":{\"from\":\"$FROM\",\"to\":\"$TO\"},\"dataset\":{\"granularity\":\"None\",\"aggregation\":{\"c\":{\"name\":\"Cost\",\"function\":\"Sum\"}},\"grouping\":[{\"type\":\"Dimension\",\"name\":\"ResourceId\"}]}}" -o json 2>&1) && break
  echo "$OUT" | grep -q 429 && { warn "호출 한도(429), 20초 후 재시도"; sleep 20; } || die "$OUT"
done
echo "$OUT" | python3 -c "
import sys, json
rows = json.load(sys.stdin)['properties']['rows']
rows.sort(key=lambda r: -r[0])
days = $DAYS
tot = sum(r[0] for r in rows)
print('기간 $FROM ~ $TO, 일평균 {:,.0f}원 → 30일 환산 {:,.0f}원'.format(tot/days, tot/days*30))
for r in rows[:15]:
    print('  {:>9,.0f}원/30일  {}'.format(r[0]/days*30, r[1].split('/')[-1]))
"
