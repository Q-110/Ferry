#!/usr/bin/env python3
import argparse
import hashlib
import json
import re
import sys
from datetime import datetime
from pathlib import Path


UUID_RE = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
ASSET_RE = re.compile(r"^[a-z0-9-]{1,64}$")


def require(condition: bool, message: str) -> None:
    if not condition:
        raise ValueError(message)


def require_timestamp(value: str, field: str) -> None:
    require(isinstance(value, str) and value.endswith("Z"), f"{field} 必须为 UTC ISO 8601")
    datetime.fromisoformat(value.replace("Z", "+00:00"))


def require_uuid(value: str, field: str) -> None:
    require(isinstance(value, str) and UUID_RE.fullmatch(value), f"{field} 不是小写 UUID")


def validate_pair(data: dict) -> None:
    require(isinstance(data["token"], str) and data["token"], "token 为空")
    require_uuid(data["serverId"], "serverId")
    require(bool(data["serverName"]), "serverName 为空")
    require_timestamp(data["pairedAtUtc"], "pairedAtUtc")


def validate_status(data: dict) -> None:
    require(data["kind"] in {"direct", "derp", "peerRelay", "unknown"}, "路径类型无效")
    require(data["relay"] is None or isinstance(data["relay"], str), "relay 类型无效")
    require_timestamp(data["checkedAtUtc"], "checkedAtUtc")


def validate_clipboard(data: dict) -> None:
    require_uuid(data["id"], "id")
    require(data["origin"] in {"windows", "iphone"}, "origin 无效")
    require_timestamp(data["createdAtUtc"], "createdAtUtc")
    require(isinstance(data["complete"], bool), "complete 必须为布尔值")
    require(isinstance(data["representations"], list) and data["representations"], "表示列表为空")
    for item in data["representations"]:
        require(ASSET_RE.fullmatch(item["assetId"]), "assetId 无效")
        require(bool(item["mediaType"]), "mediaType 为空")
        require(isinstance(item["length"], int) and item["length"] >= 0, "length 无效")
        require(SHA256_RE.fullmatch(item["sha256"]), "sha256 无效")
    if data["id"] == "183e8cc6-b461-42a4-b772-4d36627adac3":
        digest = hashlib.sha256("Hello Ferry!".encode("utf-8")).hexdigest()
        require(data["representations"][0]["sha256"] == digest, "示例文本摘要不符")


def validate_clipboard_history(data: dict) -> None:
    require(isinstance(data["items"], list), "items 必须是数组")
    for item in data["items"]:
        validate_clipboard(item)
        if "previewText" in item:
            require(
                item["previewText"] is None or isinstance(item["previewText"], str),
                "previewText 必须为字符串或 null",
            )


def validate_event(data: dict) -> None:
    require(isinstance(data["id"], int) and data["id"] >= 1, "事件 ID 无效")
    require(data["type"] in {"clipboard", "file"}, "事件类型无效")
    require_uuid(data["entityId"], "entityId")
    require_timestamp(data["createdAtUtc"], "createdAtUtc")


def validate_file_transfer(data: dict) -> None:
    require_uuid(data["id"], "id")
    require(data["direction"] in {"toWindows", "toiPhone"}, "direction 无效")
    require(
        data["state"] in {"uploading", "ready", "completed", "canceled", "failed"},
        "state 无效",
    )
    require(bool(data["name"]) and len(data["name"]) <= 255, "name 无效")
    require(bool(data["mediaType"]), "mediaType 为空")
    require(isinstance(data["length"], int) and data["length"] >= 0, "length 无效")
    require_timestamp(data["lastModifiedUtc"], "lastModifiedUtc")
    require(SHA256_RE.fullmatch(data["sha256"]), "sha256 无效")
    require(isinstance(data["chunkSize"], int) and 1 <= data["chunkSize"] <= 67108864, "chunkSize 无效")
    hashes = data["chunkHashes"]
    require(isinstance(hashes, list), "chunkHashes 无效")
    require(all(SHA256_RE.fullmatch(value) for value in hashes), "分块摘要无效")
    expected_count = (data["length"] + data["chunkSize"] - 1) // data["chunkSize"]
    require(len(hashes) == expected_count, "分块摘要数量与文件长度不符")
    completed = data["completedChunks"]
    require(isinstance(completed, list), "completedChunks 无效")
    require(len(completed) == len(set(completed)), "completedChunks 重复")
    require(all(isinstance(index, int) and 0 <= index < expected_count for index in completed), "分块序号越界")
    require_timestamp(data["createdAtUtc"], "createdAtUtc")


def validate_error(data: dict) -> None:
    require(data == {"code": "relay_required", "message": data["message"]}, "错误码不符")
    require(bool(data["message"]), "错误消息为空")


def validate_health(data: dict) -> None:
    require(data["status"] == "ok", "status 无效")
    require(bool(data["serverName"]), "serverName 为空")
    require(bool(data["version"]), "version 为空")


VALIDATORS = {
    "pair-response.json": validate_pair,
    "status-direct.json": validate_status,
    "status-relay.json": validate_status,
    "clipboard-complete.json": validate_clipboard,
    "clipboard-history.json": validate_clipboard_history,
    "event.json": validate_event,
    "events-response.json": lambda data: (
        require(isinstance(data["cursor"], int) and data["cursor"] >= 0, "cursor 无效"),
        require(isinstance(data["events"], list), "events 无效"),
        [validate_event(event) for event in data["events"]],
    ),
    "file-transfer-uploading.json": validate_file_transfer,
    "file-transfer-ready.json": validate_file_transfer,
    "error-relay-required.json": validate_error,
    "health.json": validate_health,
}


def main() -> None:
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, "reconfigure"):
            stream.reconfigure(encoding="utf-8", errors="replace")
    root = Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description="校验 Ferry 共享协议样例")
    parser.add_argument("--fixtures", type=Path, default=root / "contracts" / "fixtures")
    args = parser.parse_args()

    openapi = (root / "contracts" / "openapi.yaml").read_text(encoding="utf-8")
    for endpoint in ("/pair", "/events", "/clipboard", "/files/{id}/chunks/{index}"):
        require(endpoint in openapi, f"OpenAPI 缺少 {endpoint}")

    for name, validator in VALIDATORS.items():
        path = args.fixtures / name
        require(path.is_file(), f"缺少样例 {name}")
        data = json.loads(path.read_text(encoding="utf-8"))
        validator(data)
    print(f"已校验 {len(VALIDATORS)} 个协议样例")


if __name__ == "__main__":
    main()
