import datetime as dt
import unittest
from unittest.mock import Mock

from cloudtrail import match_event
from history import calls_for_slot
from traffic import check_fixture, request_args


class UsageTests(unittest.TestCase):
    def test_history_is_repeatable(self):
        rows = [r for slot in range(1, 51) for r in calls_for_slot(slot)]
        self.assertEqual(len(rows), 618)
        self.assertEqual([r["slot"] for r in rows if r["job"] == "month-close"], [37])
        self.assertEqual(calls_for_slot(37), calls_for_slot(37))

    def test_parameter_history_does_not_request_decryption(self):
        method, args = request_args(calls_for_slot(37)[-1], "example-fixture", "us-east-1", "111111111111")
        self.assertEqual(method, "get_parameter_history")
        self.assertEqual(args, {"Name": "/example-fixture/billing-export-mode"})

    def test_expired_role_is_rejected(self):
        account = "111111111111"
        role = "example-fixture-billing"
        sts, iam = Mock(), Mock()
        sts.get_caller_identity.return_value = {
            "Account": account, "Arn": f"arn:aws:sts::{account}:assumed-role/example-fixture-engineer/operator"
        }
        iam.get_role.return_value = {"Role": {
            "Arn": f"arn:aws:iam::{account}:role/{role}",
            "Tags": [
                {"Key": "FixtureSlot", "Value": "37"},
                {"Key": "run_token", "Value": "run-example"},
                {"Key": "Expires", "Value": "2000-01-01T00:00:00Z"},
            ],
        }}
        with self.assertRaisesRegex(ValueError, "expired"):
            check_fixture(sts, iam, account, "example-fixture", role, 37, "run-example", dt.datetime.now(dt.timezone.utc))

    def test_cloudtrail_matches_only_the_exact_successful_read(self):
        row = {"event": "GetParameter", "service": "ssm"}
        event = {
            "requestID": "request-example",
            "eventName": "GetParameter",
            "eventSource": "ssm.amazonaws.com",
            "recipientAccountId": "111111111111",
            "userIdentity": {"arn": "example-principal"},
            "readOnly": True,
        }
        requests = {"request-example": row}
        self.assertIs(match_event(event, requests, "example-principal", "111111111111"), row)
        self.assertIsNone(match_event(event | {"errorCode": "AccessDenied"}, requests, "example-principal", "111111111111"))
        self.assertIsNone(match_event(event, requests, "different-principal", "111111111111"))
        self.assertIsNone(match_event(event | {"readOnly": False}, requests, "example-principal", "111111111111"))


if __name__ == "__main__":
    unittest.main()
