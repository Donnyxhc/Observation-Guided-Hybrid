"""Smoke check the feat planner's streaming, image input, and tool calling."""

import base64
import io
import json
import os
from pathlib import Path
import sys
import time

from PIL import Image


def main():
    source = Path(os.environ.get(
        "HEXASHELL_FEAT_SOURCE_ROOT",
        str(Path(__file__).resolve().parents[1]),
    )).resolve()
    sys.path.insert(0, str(source))
    api = os.environ.get("PLANNER_API", "responses")
    if api == "responses":
        from hexashell.runtime.responses import ResponsesGateway as Gateway
    elif api == "openai":
        from hexashell.runtime.llm import Gateway
    else:
        raise ValueError("PLANNER_API 必须是 openai 或 responses")

    key = os.environ.get("RELAY_API_KEY") or os.environ.get("OPENAI_API_KEY", "")
    if not key or any(c.isspace() for c in key):
        raise ValueError("API Key 为空或含空白字符，请在终端重新输入")
    base = os.environ.get("PLANNER_BASE_URL", "").rstrip("/")
    if not base or base.endswith(("/responses", "/chat/completions")):
        raise ValueError("PLANNER_BASE_URL 必须是基地址，不包含 /responses 或 /chat/completions")
    model = os.environ.get("PLANNER_MODEL", "gpt-6.3-astra")
    picture = io.BytesIO()
    Image.new("RGB", (128, 128), (0, 0, 255)).save(picture, format="PNG")
    encoded = base64.b64encode(picture.getvalue()).decode("ascii")
    tools = [{"type": "function", "function": {
        "name": "api_probe", "description": "Report the observed image color.",
        "parameters": {"type": "object", "properties": {
            "color": {"type": "string", "enum": ["red", "green", "blue"]}},
            "required": ["color"], "additionalProperties": False},
    }}]

    def log(event):
        print("API 请求：", json.dumps({k: event[k] for k in
              ("attempt", "status", "seconds", "error") if k in event},
              ensure_ascii=False), flush=True)

    gateway = Gateway(base, key, model, reasoning_effort="xhigh",
                      max_tokens=int(os.environ.get("OPENAI_MAX_TOKENS", "8192")),
                      request_timeout_s=300, retries=0, log=log)
    try:
        print(f"源码：{source}\n请求地址：{gateway.url}\n模型：{model}\n协议：{api}", flush=True)
        messages = [{"role": "user", "content": [
            {"type": "text", "text": "Inspect the image and call api_probe with its solid background color. Do not answer in prose."},
            {"type": "image_url", "image_url": {"url": "data:image/png;base64," + encoded}},
        ]}]
        reply = gateway.ask(messages, tools, deadline=time.monotonic() + 300)
        calls = [c.get("function", {}) for c in reply.calls]
        passed = any(c.get("name") == "api_probe" and
                     json.loads(c.get("arguments") or "{}").get("color") == "blue"
                     for c in calls)
        if not passed:
            raise RuntimeError(f"未收到正确的颜色工具调用；reply={reply.text!r}; calls={reply.calls!r}")
        print("第一轮通过：图像识别及工具调用。", flush=True)
        assistant = {"role": "assistant", "content": reply.text or "", "tool_calls": reply.calls}
        if "_blocks" in reply.raw_message:
            assistant["_blocks"] = reply.raw_message["_blocks"]
        messages.append(assistant)
        receipt = os.urandom(4).hex()
        for call in reply.calls:
            messages.append({"role": "tool", "tool_call_id": call["id"],
                             "content": json.dumps({"color": "blue", "receipt": receipt})})
        messages.append({"role": "user", "content":
                         "Read the receipt from the tool result and reply exactly VERIFIED- followed by that receipt. Do not call tools."})
        followup = gateway.ask(messages, tools, deadline=time.monotonic() + 300)
        if followup.calls or followup.text.strip() != "VERIFIED-" + receipt:
            raise RuntimeError("第二轮未正确读取工具结果，请检查多轮接口兼容性")
        print("检查通过：图像输入、工具调用、工具结果回传和第二轮对话（stream=True）。")
    finally:
        gateway.close()


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        print(f"API 检查失败：{type(exc).__name__}: {exc}", file=sys.stderr)
        sys.exit(1)
