"""Unit tests for the Lambda handler (DynamoDB is mocked with moto)."""
import json
import os
import sys
from datetime import datetime, timedelta, timezone

import boto3
import pytest
from moto import mock_aws

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "src"))
os.environ.setdefault("AWS_DEFAULT_REGION", "us-east-1")
os.environ.setdefault("AWS_ACCESS_KEY_ID", "testing")
os.environ.setdefault("AWS_SECRET_ACCESS_KEY", "testing")
os.environ["TABLE_NAME"] = "EquipmentLoans"
os.environ["API_KEY"] = "test-key-0123456789"

import app  # noqa: E402


@pytest.fixture()
def table():
    with mock_aws():
        ddb = boto3.resource("dynamodb", region_name="us-east-1")
        ddb.create_table(
            TableName="EquipmentLoans",
            KeySchema=[{"AttributeName": "loan_id", "KeyType": "HASH"}],
            AttributeDefinitions=[{"AttributeName": "loan_id", "AttributeType": "S"}],
            BillingMode="PAY_PER_REQUEST",
        )
        app._table = None  # make the handler use the mocked table
        yield
        app._table = None


def make_event(method, path, body=None, query=None, key="test-key-0123456789"):
    """Build a Function URL (v2) event."""
    headers = {"content-type": "application/json"}
    if key is not None:
        headers["x-api-key"] = key
    return {
        "rawPath": path,
        "headers": headers,
        "queryStringParameters": query,
        "requestContext": {"http": {"method": method, "path": path}},
        "body": json.dumps(body) if body is not None else None,
    }


def call(method, resource, body=None, loan_id=None, query=None):
    path = resource.replace("{loan_id}", loan_id) if loan_id else resource
    result = app.handler(make_event(method, path, body, query), None)
    return result["statusCode"], json.loads(result["body"])


def future(days=7):
    return (datetime.now(timezone.utc) + timedelta(days=days)).strftime("%Y-%m-%d")


def new_loan(**overrides):
    payload = {
        "equipment_name": "Oscilloscope Rigol DS1054Z",
        "borrower_name": "Rasyid",
        "due_date": future(),
    }
    payload.update(overrides)
    return call("POST", "/loans", payload)


def test_create_returns_201(table):
    status, body = new_loan(notes="Lab IoT")
    assert status == 201
    assert body["status"] == "BORROWED"
    assert len(body["loan_id"]) == 36
    assert body["borrowed_at"] == body["created_at"]
    assert body["notes"] == "Lab IoT"


@pytest.mark.parametrize(
    "overrides",
    [
        {"equipment_name": ""},
        {"equipment_name": 123},
        {"borrower_name": "x" * 101},
        {"due_date": "2026-13-45"},
        {"due_date": "26-01-01"},
        {"due_date": "20260101"},
        {"due_date": "2000-01-01"},  # in the past
        {"notes": "n" * 501},
        {"status": "RETURNED"},  # not accepted on create
        {"loan_id": "my-own-id"},  # client must not set its own id
    ],
)
def test_create_rejects_invalid_input(table, overrides):
    status, body = new_loan(**overrides)
    assert status == 400
    assert "error" in body


def test_create_rejects_missing_fields_and_bad_json(table):
    status, _ = call("POST", "/loans", {"equipment_name": "Arduino"})
    assert status == 400
    status, _ = call("POST", "/loans")  # no body
    assert status == 400
    for raw in ("{oops", "[1]"):
        event = make_event("POST", "/loans")
        event["body"] = raw
        assert app.handler(event, None)["statusCode"] == 400


def test_get_existing_and_missing(table):
    _, created = new_loan()
    status, body = call("GET", "/loans/{loan_id}", loan_id=created["loan_id"])
    assert status == 200 and body["loan_id"] == created["loan_id"]

    missing = "00000000-0000-4000-8000-000000000000"
    assert call("GET", "/loans/{loan_id}", loan_id=missing)[0] == 404


def test_get_rejects_malformed_id(table):
    assert call("GET", "/loans/{loan_id}", loan_id="not-a-uuid")[0] == 400
    assert call("GET", "/loans/{loan_id}", loan_id="' OR 1=1 --")[0] == 400


def test_list_with_filter_and_limit(table):
    _, a = new_loan(equipment_name="Laptop A")
    new_loan(equipment_name="Laptop B")
    call("PUT", "/loans/{loan_id}", {"status": "RETURNED"}, loan_id=a["loan_id"])

    status, body = call("GET", "/loans")
    assert status == 200 and body["count"] == 2

    _, returned = call("GET", "/loans", query={"status": "RETURNED"})
    assert [i["equipment_name"] for i in returned["items"]] == ["Laptop A"]

    _, limited = call("GET", "/loans", query={"limit": "1"})
    assert limited["count"] == 1

    assert call("GET", "/loans", query={"status": "LOST"})[0] == 400
    assert call("GET", "/loans", query={"limit": "0"})[0] == 400
    assert call("GET", "/loans", query={"limit": "abc"})[0] == 400


def test_update_status_sets_returned_at(table):
    _, created = new_loan()
    lid = created["loan_id"]

    status, body = call("PUT", "/loans/{loan_id}", {"status": "RETURNED"}, loan_id=lid)
    assert status == 200
    assert body["status"] == "RETURNED" and "returned_at" in body

    status, body = call("PUT", "/loans/{loan_id}", {"status": "BORROWED"}, loan_id=lid)
    assert status == 200 and "returned_at" not in body


def test_update_changes_fields(table):
    _, created = new_loan()
    new_due = future(14)
    status, body = call(
        "PUT", "/loans/{loan_id}", {"due_date": new_due, "notes": "extended"},
        loan_id=created["loan_id"],
    )
    assert status == 200
    assert body["due_date"] == new_due
    assert body["equipment_name"] == created["equipment_name"]
    assert body["updated_at"] >= created["updated_at"]


def test_update_validation_and_not_found(table):
    _, created = new_loan()
    lid = created["loan_id"]
    assert call("PUT", "/loans/{loan_id}", {}, loan_id=lid)[0] == 400
    assert call("PUT", "/loans/{loan_id}", {"status": "LOST"}, loan_id=lid)[0] == 400
    assert call("PUT", "/loans/{loan_id}", {"loan_id": "x"}, loan_id=lid)[0] == 400

    missing = "00000000-0000-4000-8000-000000000000"
    status, _ = call("PUT", "/loans/{loan_id}", {"notes": "x"}, loan_id=missing)
    assert status == 404
    # the failed update must not have created the item
    assert call("GET", "/loans/{loan_id}", loan_id=missing)[0] == 404


def test_delete_then_gone(table):
    _, created = new_loan()
    lid = created["loan_id"]
    assert call("DELETE", "/loans/{loan_id}", loan_id=lid)[0] == 200
    assert call("GET", "/loans/{loan_id}", loan_id=lid)[0] == 404
    assert call("DELETE", "/loans/{loan_id}", loan_id=lid)[0] == 404


def test_unknown_route_and_server_error(table, monkeypatch):
    assert call("PATCH", "/loans")[0] == 404

    def boom():
        raise RuntimeError("secret internal detail")

    monkeypatch.setattr(app, "get_table", boom)
    status, body = new_loan()
    assert status == 500
    assert "secret" not in json.dumps(body)


@pytest.mark.parametrize("key", [None, "", "wrong-key", "test-key-0123456789 "])
def test_wrong_api_key_returns_403(table, key):
    result = app.handler(make_event("GET", "/loans", key=key), None)
    assert result["statusCode"] == 403
    assert json.loads(result["body"]) == {"error": "Forbidden"}


def test_unknown_route_without_key_returns_403(table):
    result = app.handler(make_event("GET", "/admin", key=None), None)
    assert result["statusCode"] == 403


def test_no_api_key_configured_returns_403(table, monkeypatch):
    monkeypatch.delenv("API_KEY")
    result = app.handler(make_event("GET", "/loans", key=""), None)
    assert result["statusCode"] == 403


def test_trailing_slash_is_accepted(table):
    result = app.handler(make_event("GET", "/loans/"), None)
    assert result["statusCode"] == 200


def test_restore_puts_back_missing_items_only(table):
    _, kept = new_loan(equipment_name="kept")
    gone = {
        "loan_id": "7a93655f-d5bc-4e02-b661-a2a4b45639ba",
        "equipment_name": "gone",
        "borrower_name": "x",
        "due_date": future(),
        "status": "BORROWED",
    }
    result = app.handler({"action": "restore", "items": [gone, kept]}, None)
    assert result == {"restored": 1, "skipped": 1}
    status, body = call("GET", "/loans/{loan_id}", loan_id=gone["loan_id"])
    assert status == 200 and body["equipment_name"] == "gone"
    assert call("GET", "/loans/{loan_id}", loan_id=kept["loan_id"])[1]["equipment_name"] == "kept"


def test_restore_skips_items_without_a_valid_id(table):
    items = [{"loan_id": "not-a-uuid"}, {"equipment_name": "no id"}, "text"]
    result = app.handler({"action": "restore", "items": items}, None)
    assert result == {"restored": 0, "skipped": 3}


def test_restore_is_not_reachable_through_the_function_url(table):
    event = make_event("POST", "/loans", key=None)
    event["action"] = "restore"
    event["items"] = [{"loan_id": "7a93655f-d5bc-4e02-b661-a2a4b45639ba"}]
    result = app.handler(event, None)
    assert result["statusCode"] == 403
    assert call("GET", "/loans")[1]["count"] == 0
