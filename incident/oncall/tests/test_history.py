import collections
import datetime
import json
from pathlib import Path
import statistics
import unittest


class HistoryTest(unittest.TestCase):
    def test_seeded_window_and_repeated_causes(self):
        root = Path(__file__).resolve().parents[1] / "history"
        alerts = [json.loads(line) for line in (root / "alerts.jsonl").read_text().splitlines()]
        dates = [datetime.date.fromisoformat(row["received_at"][:10]) for row in alerts]
        self.assertEqual((max(dates) - min(dates)).days + 1, 30)
        self.assertEqual(len(alerts), 48)
        self.assertEqual(len({row["alert_id"] for row in alerts}), len(alerts))
        self.assertEqual({row["provenance"] for row in alerts}, {"seeded"})
        pages = collections.Counter(row["service"] for row in alerts)
        self.assertEqual(len(pages), 6)
        self.assertEqual(pages.most_common(1), [("document-service", 14)])
        incidents = {row["incident_id"]: row for row in alerts}
        recurrence = collections.Counter(row["pattern"] for row in incidents.values())
        self.assertEqual(recurrence, {"oom": 5, "config": 4, "startup": 4})
        self.assertAlmostEqual(
            statistics.mean(row["recovery_minutes"] for row in incidents.values()), 14.384615,
            places=6,
        )
        memory = (root / "bot-memory.md").read_text()
        notes = " ".join(p.read_text() for p in (root / "postmortems").glob("*.md"))
        for identifier in incidents:
            self.assertIn(identifier, memory)
            self.assertIn(identifier, notes)
