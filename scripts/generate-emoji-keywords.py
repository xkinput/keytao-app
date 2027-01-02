#!/usr/bin/env python3
"""Generate the shared Chinese and English emoji index from pinned Unicode CLDR data."""

import argparse
import json
from pathlib import Path
import re
import urllib.request


ROOT = Path(__file__).resolve().parents[1]
REVISION = "7d2b9cb11cec08f4d333ad73209deb3df0711c3b"  # CLDR 49.0.0
BASE_URL = f"https://raw.githubusercontent.com/unicode-org/cldr-json/{REVISION}/"
SOURCES = {
    "annotations.json": "cldr-json/cldr-annotations-full/annotations/zh/annotations.json",
    "annotationsDerived.json": "cldr-json/cldr-annotations-derived-full/annotationsDerived/zh/annotations.json",
    "en_annotations.json": "cldr-json/cldr-annotations-full/annotations/en/annotations.json",
    "en_annotationsDerived.json": "cldr-json/cldr-annotations-derived-full/annotationsDerived/en/annotations.json",
    "LICENSE": "LICENSE",
}
RESOURCES = ROOT / "crates/keytao-theme/resources"

# Everyday Chinese words CLDR does not list. They go last, so names keep their rank.
EXTRA_ZH = {
    "👍": "点赞 厉害 牛逼",
    "👎": "弱 差评",
    "💪": "努力 奋斗 厉害",
    "🙏": "求求 抱拳",
    "👋": "拜拜",
    "✌️": "剪刀手",
    "☝️": "第一",
    "😂": "笑死 哭笑不得",
    "🤣": "笑死",
    "😏": "坏笑 勾引",
    "😅": "流汗",
    "😓": "流汗",
    "😭": "崩溃",
    "😫": "崩溃 抓狂",
    "😤": "哼",
    "😡": "骂人 抓狂",
    "🤬": "骂人 发疯",
    "🤪": "发疯",
    "🫠": "裂开",
    "💔": "裂开 分手 失恋",
    "😔": "孤独 抱歉",
    "🥺": "求求 可爱",
    "😘": "么么哒",
    "😚": "么么哒",
    "🥰": "可爱 满足",
    "😊": "可爱 满足",
    "😎": "帅",
    "🤤": "馋",
    "😴": "做梦",
    "🫡": "嗯",
    "🍉": "吃瓜",
    "🐶": "狗头 可爱",
    "🐱": "可爱 萌",
    "🐰": "可爱 萌",
    "🐮": "牛逼",
    "🍡": "汤圆 元宵",
    "🥣": "汤圆 元宵",
    "🍊": "橙子",
    "🍑": "桃子",
    "🥤": "可乐",
    "🌼": "菊花",
    "🏵": "菊花",
    "🚕": "司机",
    "👨": "爸爸 老公 帅哥",
    "👩": "妈妈 老婆 美女",
    "👦": "弟弟 哥哥 帅哥",
    "👧": "妹妹 姐姐 美女",
    "🧍": "单身 孤独",
    "👪": "家人",
    "💼": "开会 加班",
    "📝": "作业",
    "📚": "作业 看书",
    "📖": "看书",
    "🏃": "下班",
    "🧳": "旅游 放假",
    "✈️": "旅游 放假",
    "🏖": "旅游 放假 海边 夏天",
    "🌊": "大海 海边",
    "☁️": "阴天",
    "🌅": "早安",
    "☀️": "早安 夏天",
    "❄️": "冬天",
    "⛄": "冬天",
    "🌸": "春天",
    "🌱": "春天",
    "📍": "定位",
    "💬": "微信",
    "💴": "人民币",
    "💰": "财神 恭喜发财",
    "🧧": "新年 春节 过年 恭喜发财 财神",
    "🏮": "新年 春节 过年 元宵",
    "🧨": "新年 春节 过年",
    "🎆": "新年 春节 过年",
    "🎉": "新年 国庆",
    "🎊": "新年 过年",
    "🦁": "舞狮",
    "📈": "股票",
    "📉": "股票",
    "🐉": "端午",
    "🌹": "情人节",
    "💝": "情人节 母亲节 父亲节",
    "💐": "母亲节 教师节",
    "🎈": "儿童节",
    "❌": "错误 打叉",
    "⚙️": "设置",
    "🗑": "删除",
    "🇨🇳": "五星红旗 国庆 北京 上海",
    "🏫": "老师 学生 教师节",
    "🎓": "老师 学生",
    "🎒": "学生",
    "🏥": "护士",
    "💉": "护士",
    "🚒": "消防员",
    "🍳": "厨师",
    "💻": "程序员 加班",
    "🌾": "农民",
    "🚀": "宇航员",
    "👥": "家人 开会",
}


def offered_emoji():
    values = []
    active = False
    for line in (ROOT / "crates/keytao-theme/default-keyboard.yaml").read_text().splitlines():
        layer = re.match(r"^  ([A-Za-z0-9_]+):", line)
        if layer:
            active = layer[1].startswith("symbols_emoji_")
        if active and "value:" in line and "action:" not in line:
            # Shared emoji keys use JSON-compatible quoted YAML scalars.
            value = re.search(r'value:\s*("(?:[^"\\]|\\.)*")', line)
            if value is None:
                raise ValueError(f"Unsupported emoji key: {line}")
            values.append(json.loads(value[1]))
    if not values:
        raise ValueError("No keyboard emoji found")
    return list(dict.fromkeys(values))


def generate(sources):
    zh = {}
    en = {}
    for target, filename, section in (
        (zh, "annotations.json", "annotations"),
        (zh, "annotationsDerived.json", "annotationsDerived"),
        (en, "en_annotations.json", "annotations"),
        (en, "en_annotationsDerived.json", "annotationsDerived"),
    ):
        target.update(json.loads(sources[filename])[section]["annotations"])
    result = {}
    for emoji in offered_emoji():
        # CLDR omits emoji presentation selectors in annotation keys.
        key = emoji.replace("\ufe0f", "")
        zh_entry = zh.get(key)
        if not zh_entry or not zh_entry.get("tts"):
            raise ValueError(f"Missing CLDR Chinese annotation: {emoji!r}")
        en_entry = en.get(key)
        if not en_entry or not en_entry.get("tts"):
            raise ValueError(f"Missing CLDR English annotation: {emoji!r}")
        is_flag = len(emoji) == 2 and all("\U0001f1e6" <= c <= "\U0001f1ff" for c in emoji)
        words = (
            zh_entry["tts"]
            + zh_entry.get("default", [])
            + en_entry["tts"]
            + en_entry.get("default", [])
            + EXTRA_ZH.get(emoji, "").split()
            + (["国旗"] if is_flag else [])
        )
        result[emoji] = list(
            dict.fromkeys(word.strip().lower() for word in words if word.strip())
        )
    unknown = EXTRA_ZH.keys() - result.keys()
    assert not unknown, f"Not on the emoji keyboard: {unknown}"
    assert all(
        words and all(isinstance(word, str) and word for word in words)
        for words in result.values()
    )
    return (json.dumps(result, ensure_ascii=False, separators=(",", ":")) + "\n").encode()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="Verify generated resources without writing")
    parser.add_argument("--source-dir", type=Path, help="Read previously downloaded CLDR source files")
    args = parser.parse_args()
    sources = {}
    for filename, path in SOURCES.items():
        if args.source_dir:
            sources[filename] = (args.source_dir / filename).read_bytes()
        else:
            with urllib.request.urlopen(BASE_URL + path, timeout=30) as response:
                sources[filename] = response.read()
    if b"UNICODE LICENSE V3" not in sources["LICENSE"]:
        raise ValueError("Expected Unicode License v3")
    output = {
        "emoji-keywords-zh.json": generate(sources),
        "LICENSE-UNICODE.txt": sources["LICENSE"],
    }
    for filename, content in output.items():
        path = RESOURCES / filename
        if args.check:
            if path.read_bytes() != content:
                raise SystemExit(f"Outdated resource: {path}")
        else:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(content)
    print(f"CLDR 49.0.0: {len(json.loads(output['emoji-keywords-zh.json']))} emoji, "
          f"{len(output['emoji-keywords-zh.json'])} bytes; "
          f"{'verified' if args.check else 'generated'}")


if __name__ == "__main__":
    main()
