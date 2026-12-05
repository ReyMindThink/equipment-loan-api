"""Lambda handler for the Equipment Loan API (Lambda Function URL, payload v2).

Routes:
    POST   /loans              create a loan
    GET    /loans              list loans (?status=, ?limit=)
    GET    /loans/{loan_id}    read one loan
    PUT    /loans/{loan_id}    update a loan
    DELETE /loans/{loan_id}    delete a loan

Every request needs a valid x-api-key header.

Maintenance: a direct "aws lambda invoke" with {"action": "restore", "items": [...]}
puts back items that are missing from the table (used after a data loss).
"""
import base64
import hmac
import json
import logging
import os
import re
import uuid
from datetime import datetime, timezone
from decimal import Decimal

import boto3
from botocore.exceptions import ClientError

LOG = logging.getLogger()
LOG.setLevel(os.environ.get("LOG_LEVEL", "INFO"))

TABLE_NAME = os.environ.get("TABLE_NAME", "EquipmentLoans")

STATUSES = ("BORROWED", "RETURNED")
CREATE_FIELDS = {"equipment_name", "borrower_name", "due_date", "notes"}
UPDATE_FIELDS = CREATE_FIELDS | {"status"}
MAX_LIST_LIMIT = 100
DEFAULT_LIST_LIMIT = 50

_COLLECTION_RE = re.compile(r"^/loans/?$")
_ITEM_RE = re.compile(r"^/loans/([^/]+)/?$")
_DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")
_UUID_RE = re.compile(
    r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"
)

_table = None


class ApiError(Exception):
    """Error that is returned to the client as an HTTP response."""

    def __init__(self, status, message):
        super().__init__(message)
        self.status = status
        self.message = message


def get_table():
    """Create the table handle once and reuse it."""
    global _table
    if _table is None:
        _table = boto3.resource("dynamodb").Table(TABLE_NAME)
    return _table


def _json_default(obj):
    if isinstance(obj, Decimal):
        return int(obj) if obj == obj.to_integral_value() else float(obj)
    raise TypeError(f"Cannot serialize: {type(obj)}")


def response(status, body):
    return {
        "statusCode": status,
        "headers": {
            "Content-Type": "application/json",
            "Cache-Control": "no-store",
            "X-Content-Type-Options": "nosniff",
        },
        "body": json.dumps(body, default=_json_default),
    }


def now_iso():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def today_iso():
    return datetime.now(timezone.utc).strftime("%Y-%m-%d")


def parse_body(event):
    raw = event.get("body")
    if not raw:
        raise ApiError(400, "Request body is required (JSON object).")
    if event.get("isBase64Encoded"):
        try:
            raw = base64.b64decode(raw).decode("utf-8")
        except (ValueError, UnicodeDecodeError):
            raise ApiError(400, "Body is not valid base64/UTF-8.")
    try:
        data = json.loads(raw)
    except json.JSONDecodeError:
        raise ApiError(400, "Body is not valid JSON.")
    if not isinstance(data, dict):
        raise ApiError(400, "Body must be a JSON object.")
    return data


def validate_fields(data, allowed, *, require_all, creating):
    """Check the payload and return only the allowed, cleaned fields."""
    unknown = set(data) - allowed
    if unknown:
        raise ApiError(400, f"Unknown field(s): {', '.join(sorted(unknown))}.")

    required = {"equipment_name", "borrower_name", "due_date"}
    if require_all:
        missing = required - set(data)
        if missing:
            raise ApiError(400, f"Missing field(s): {', '.join(sorted(missing))}.")

    clean = {}
    for key in ("equipment_name", "borrower_name"):
        if key in data:
            value = data[key]
            if not isinstance(value, str) or not 1 <= len(value.strip()) <= 100:
                raise ApiError(400, f"{key} must be a string of 1-100 characters.")
            clean[key] = value.strip()

    if "notes" in data:
        value = data["notes"]
        if not isinstance(value, str) or len(value) > 500:
            raise ApiError(400, "notes must be a string of at most 500 characters.")
        clean["notes"] = value

    if "due_date" in data:
        value = data["due_date"]
        if not isinstance(value, str) or not _DATE_RE.match(value):
            raise ApiError(400, "due_date must use the format YYYY-MM-DD.")
        try:
            datetime.strptime(value, "%Y-%m-%d")
        except ValueError:
            raise ApiError(400, "due_date is not a valid calendar date.")
        if creating and value < today_iso():
            raise ApiError(400, "due_date cannot be in the past.")
        clean["due_date"] = value

    if "status" in data:
        if data["status"] not in STATUSES:
            raise ApiError(400, f"status must be one of: {', '.join(STATUSES)}.")
        clean["status"] = data["status"]

    return clean


def get_loan_id(event):
    loan_id = (event.get("pathParameters") or {}).get("loan_id", "")
    if not _UUID_RE.match(loan_id):
        raise ApiError(400, "loan_id must be a valid UUID.")
    return loan_id


def create_loan(event):
    data = validate_fields(
        parse_body(event), CREATE_FIELDS, require_all=True, creating=True
    )
    now = now_iso()
    item = {
        "loan_id": str(uuid.uuid4()),
        "status": "BORROWED",
        "borrowed_at": now,
        "created_at": now,
        "updated_at": now,
        **data,
    }
    get_table().put_item(
        Item=item, ConditionExpression="attribute_not_exists(loan_id)"
    )
    return response(201, item)


def get_loan(event):
    loan_id = get_loan_id(event)
    item = get_table().get_item(Key={"loan_id": loan_id}).get("Item")
    if not item:
        raise ApiError(404, "Loan not found.")
    return response(200, item)


def list_loans(event):
    params = event.get("queryStringParameters") or {}
    status = params.get("status")
    if status is not None and status not in STATUSES:
        raise ApiError(400, f"status must be one of: {', '.join(STATUSES)}.")
    try:
        limit = int(params.get("limit", DEFAULT_LIST_LIMIT))
    except ValueError:
        raise ApiError(400, "limit must be an integer.")
    if not 1 <= limit <= MAX_LIST_LIMIT:
        raise ApiError(400, f"limit must be between 1 and {MAX_LIST_LIMIT}.")

    kwargs = {}
    if status:
        kwargs["FilterExpression"] = "#s = :s"
        kwargs["ExpressionAttributeNames"] = {"#s": "status"}
        kwargs["ExpressionAttributeValues"] = {":s": status}

    items, start_key = [], None
    # A scan is fine for a small table. The filter runs after each page is
    # read, so keep scanning until there are enough items.
    while len(items) < limit:
        if start_key:
            kwargs["ExclusiveStartKey"] = start_key
        page = get_table().scan(**kwargs)
        items.extend(page.get("Items", []))
        start_key = page.get("LastEvaluatedKey")
        if not start_key:
            break
    items.sort(key=lambda i: i.get("created_at", ""), reverse=True)
    return response(200, {"count": len(items[:limit]), "items": items[:limit]})


def update_loan(event):
    loan_id = get_loan_id(event)
    data = validate_fields(
        parse_body(event), UPDATE_FIELDS, require_all=False, creating=False
    )
    if not data:
        raise ApiError(400, "Provide at least one field to update.")

    now = now_iso()
    sets = {"updated_at": now, **data}
    removes = []
    if data.get("status") == "RETURNED":
        sets["returned_at"] = now
    elif data.get("status") == "BORROWED":
        removes.append("returned_at")

    names, values, set_parts = {}, {}, []
    for i, (key, value) in enumerate(sets.items()):
        names[f"#k{i}"] = key  # "status" is a reserved word in DynamoDB
        values[f":v{i}"] = value
        set_parts.append(f"#k{i} = :v{i}")
    expression = "SET " + ", ".join(set_parts)
    if removes:
        expression += " REMOVE " + ", ".join(removes)

    try:
        result = get_table().update_item(
            Key={"loan_id": loan_id},
            UpdateExpression=expression,
            ConditionExpression="attribute_exists(loan_id)",
            ExpressionAttributeNames=names,
            ExpressionAttributeValues=values,
            ReturnValues="ALL_NEW",
        )
    except ClientError as err:
        if err.response["Error"]["Code"] == "ConditionalCheckFailedException":
            raise ApiError(404, "Loan not found.")
        raise
    return response(200, result["Attributes"])


def delete_loan(event):
    loan_id = get_loan_id(event)
    try:
        get_table().delete_item(
            Key={"loan_id": loan_id},
            ConditionExpression="attribute_exists(loan_id)",
        )
    except ClientError as err:
        if err.response["Error"]["Code"] == "ConditionalCheckFailedException":
            raise ApiError(404, "Loan not found.")
        raise
    return response(200, {"message": "Loan deleted.", "loan_id": loan_id})


def restore_items(event):
    """Put back backed-up items that are missing from the table.

    This only runs for a direct Lambda invoke, which needs IAM credentials.
    Events that come through the Function URL always have requestContext, so
    internet clients cannot reach it.
    """
    restored = skipped = 0
    for item in event.get("items") or []:
        if not isinstance(item, dict) or not _UUID_RE.match(str(item.get("loan_id", ""))):
            skipped += 1
            continue
        try:
            get_table().put_item(
                Item=item, ConditionExpression="attribute_not_exists(loan_id)"
            )
            restored += 1
        except ClientError as err:
            if err.response["Error"]["Code"] != "ConditionalCheckFailedException":
                raise
            skipped += 1  # already in the table, leave it as it is
    return {"restored": restored, "skipped": skipped}


ROUTES = {
    ("POST", "/loans"): create_loan,
    ("GET", "/loans"): list_loans,
    ("GET", "/loans/{loan_id}"): get_loan,
    ("PUT", "/loans/{loan_id}"): update_loan,
    ("DELETE", "/loans/{loan_id}"): delete_loan,
}


def is_authorized(event):
    """Compare the x-api-key header with the API_KEY environment variable."""
    expected = os.environ.get("API_KEY", "")
    supplied = (event.get("headers") or {}).get("x-api-key", "")
    return bool(expected) and hmac.compare_digest(
        supplied.encode("utf-8"), expected.encode("utf-8")
    )


def resolve(event):
    """Return (method, route name, path parameters) for a Function URL event."""
    http = (event.get("requestContext") or {}).get("http") or {}
    method = http.get("method", "").upper()
    path = event.get("rawPath", "")
    if _COLLECTION_RE.match(path):
        return method, "/loans", {}
    match = _ITEM_RE.match(path)
    if match:
        return method, "/loans/{loan_id}", {"loan_id": match.group(1)}
    return method, None, {}


def handler(event, context):
    if "requestContext" not in event and event.get("action") == "restore":
        return restore_items(event)
    method, route_name, params = resolve(event)
    LOG.info(
        json.dumps(
            {
                "msg": "request",
                "method": method,
                "route": route_name,
                "request_id": getattr(context, "aws_request_id", None),
            }
        )
    )
    if not is_authorized(event):
        return response(403, {"error": "Forbidden"})
    route = ROUTES.get((method, route_name))
    if route is None:
        return response(404, {"error": "Route not found."})
    event["pathParameters"] = params
    try:
        return route(event)
    except ApiError as err:
        return response(err.status, {"error": err.message})
    except Exception:  # log the details, return a generic message
        LOG.exception("Unhandled error")
        return response(500, {"error": "Internal server error."})
