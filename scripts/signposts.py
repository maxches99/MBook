#!/usr/bin/env python3
"""Сводка сигнпостов MBook из `log stream --signpost --style ndjson`.

Интервалы склеиваются по имени и идентификатору; для каждого имени —
число, медиана, 95-й перцентиль и максимум. События («Память») печатаются
как есть. Бюджеты — из ARCHITECTURE §4.6.
"""
import json, sys
from datetime import datetime

BUDGETS = {
    "Первая страница": 400,
    "Смена страницы": 16,
    "Отрисовка страницы": 16,
    "Индексация книги": 20_000,
}

def stamp(text):
    # 2026-09-23 05:15:05.428008-0700
    return datetime.strptime(text[:26], "%Y-%m-%d %H:%M:%S.%f").timestamp() * 1000

def main(path):
    begins, spans, events = {}, {}, []
    for line in open(path, encoding="utf-8"):
        if not line.startswith("{"):
            continue
        entry = json.loads(line)
        name, kind = entry.get("signpostName"), entry.get("signpostType")
        key = (name, entry.get("signpostID"))
        if kind == "begin":
            begins[key] = (stamp(entry["timestamp"]), entry.get("eventMessage", ""))
        elif kind == "end" and key in begins:
            start, message = begins.pop(key)
            end_message = entry.get("eventMessage", "")
            spans.setdefault(name, []).append((stamp(entry["timestamp"]) - start, message, end_message))
        elif kind == "event":
            events.append((name, entry.get("eventMessage", "")))

    print(f"{'интервал':<22} {'n':>4} {'медиана':>9} {'p95':>9} {'макс':>9}  бюджет")
    for name, items in sorted(spans.items(), key=lambda kv: -sum(d for d, *_ in kv[1])):
        values = sorted(d for d, *_ in items)
        median = values[len(values) // 2]
        p95 = values[min(len(values) - 1, int(len(values) * 0.95))]
        budget = BUDGETS.get(name)
        verdict = "" if budget is None else (f"< {budget} мс ✓" if p95 < budget else f"< {budget} мс ✗")
        print(f"{name:<22} {len(values):>4} {median:>8.1f}  {p95:>8.1f}  {values[-1]:>8.1f}  {verdict}")
    slowest = sorted(((d, n, m, e) for n, items in spans.items() if n == "Вёрстка главы"
                      for d, m, e in items), reverse=True)[:5]
    if slowest:
        print("\nСамые долгие главы:")
        for d, _, m, e in slowest:
            print(f"  {d:8.1f} мс  {m} — {e}")
    if events:
        print("\nСобытия:")
        for name, message in events:
            print(f"  {name}: {message}")

if __name__ == "__main__":
    main(sys.argv[1])
