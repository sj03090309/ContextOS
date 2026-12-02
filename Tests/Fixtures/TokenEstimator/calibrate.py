"""Reproduce plain-text reference counts and local density estimates.

From repo root, run this file with numpy==2.5.5, scipy==1.18.1,
regex==2026.11.30, tokenizers==0.23.3 and tiktoken==0.14.0. The experiment downloads public vocabulary data into a temporary
cache. No tokenizer dependencies or network requests are used by ContextOS.
"""
import ast
import json
import math
import os
from pathlib import Path
import subprocess
import tempfile

import numpy as np
import regex
from scipy.optimize import lsq_linear
from tokenizers import Tokenizer
import tiktoken
from tiktoken.load import load_tiktoken_bpe


HERE = Path(__file__).parent
CACHE = Path(tempfile.gettempdir()) / "contextos-public-tokenizers"
MODELS = {
    "qwen-coder": ("Qwen/Qwen3-Coder-Next", "a7fbcb5c0e12d62a448eaa0e260346bf5dcc0feb"),
    "qwen-3.8": ("Qwen/Qwen3.8-27B", "37561816e66b5b9153b1b64c10968c18c1e6f4a0"),
    "deepseek-v3.2-v4": ("deepseek-ai/DeepSeek-V4.1-Flash", "314113f8a7dadb388215396ba5fbee2c610a04d6"),
    "glm-4.7": ("zai-org/GLM-4.7", "602d01efcdd332c5238ca4bcede555defbe83eb7"),
    "glm-5.3": ("zai-org/GLM-5.3", "ba32f8c19c8738e2c57c71798c601d477a7bf844"),
    "devstral-small-2": ("mistralai/Devstral-Small-2-24B-Instruct-2512", "d9ff3a2e073c5593f4d4fef4513eb067e862839f"),
    "kimi-k3": ("moonshotai/Kimi-K3", "0352df43ab9ad7b90c37b473adbcdda2d4a7a66b"),
}
CORPUS_REVISION = "5b3b666d2c4b6df0ff9e74d5453f2eeefd8d9df2"
CORPUS_PATHS = [
    "README.md", "Sources/ContextOSCore/Model/Models.swift",
    "Sources/ContextOSCore/Service/ContextService.swift", "scripts/benchmark_context.py",
]
HELD_OUT_PATHS = [
    "Sources/ContextOSCore/Optimizer/ContextOptimizer.swift", "Sources/ContextOSCore/Optimizer/CodeSlicer.swift",
    "scripts/verify_contract.py", "Tests/ContextOSCoreTests/OptimizerTests.swift",
]
# Cover scripts underrepresented in the project. Each row is a training example.
EXTRAS = """
Store the first successful result and return it when the customer asks again.
Compare all token counts for the messages queued for delivery.
오늘은 데이터베이스의 연결 오류를 해결하고 한글 검색 인덱스를 다시 만들었습니다.
사용자가 입력한 파일 이름이 이미 있으면 경고하고 기존 문서를 보존하세요.
조합형 문자와 완성형 음절의 길이는 서로 다르게 계산될 수 있습니다.
请检查配置文件中的数据库地址并重新启动索引服务。
返回已经修改的文件路径，保留旧版本用于恢复。
日本語の文字は複数のサブワードに分かれる場合があります。
ひらがなとカタカナのトークンを別々に確認しましょう。
Проверяйте размер каждого сообщения перед отправкой пользователю.
يجب التأكد من عدد الرموز المستخدمة في النص قبل إرسال الطلب.
Καταγράψτε τις αλλαγές και αποθηκεύστε το νέο αρχείο.
✨✅⚡⏱⌨☀☁❄☕✈
💻🧑‍🔬🚗🌲🛟🎸🍄👩‍🚀😂🧱🐈🫶
1029384756019283746510293847560192837465
{"a":[12,33],"items":{"a_b":true,"key":"newValue"}}
""".strip().splitlines()


def reference_file(repo, revision, name):
    path = CACHE / revision / name
    if not path.exists():
        path.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(["curl", "-fsSL", "--retry", "2", "-o", str(path.with_suffix(".part")),
                        f"https://huggingface.co/{repo}/resolve/{revision}/{name}"], check=True)
        path.with_suffix(".part").replace(path)
    return path


def encoder(profile):
    if profile in ("cl100k_base", "o200k_base"):
        return tiktoken.get_encoding(profile).encode_ordinary
    repo, revision = MODELS[profile]
    if profile == "kimi-k3":
        # Read only the literal regex alternatives. No downloaded code is run.
        tree = ast.parse(reference_file(repo, revision, "tokenization_kimi.py").read_text())
        assignment = next(n for n in ast.walk(tree) if isinstance(n, ast.Assign)
                          and any(isinstance(t, ast.Name) and t.id == "pat_str" for t in n.targets))
        pattern = "|".join(ast.literal_eval(assignment.value.args[0]))
        ranks = load_tiktoken_bpe(str(reference_file(repo, revision, "tiktoken.model")))
        return tiktoken.Encoding(name=profile, pat_str=pattern, mergeable_ranks=ranks,
                                 special_tokens={}).encode_ordinary
    tokenizer = Tokenizer.from_file(str(reference_file(repo, revision, "tokenizer.json")))
    return lambda text: tokenizer.encode(text, add_special_tokens=False).ids


def features(text):
    # Same feature order as TextTokenDensity.swift. One space unit per run of 8.
    result = np.zeros(12)
    prev = ""
    run = 0
    for char in text:
        code = ord(char)
        if char.isascii() and char.isalpha():
            result[0] += 1
            if not (prev.isascii() and prev.isalpha()) or (prev.islower() and char.isupper()):
                result[1] += 1
        elif 48 <= code <= 57:
            result[2] += 1
        elif char in " \t":
            run = run + 1 if prev in (" ", "\t") else 1
            result[3] += run % 8 == 1
        elif char in "\r\n":
            result[4] += 1
        elif code < 128:
            result[5] += 1
        elif 0xac00 <= code <= 0xd7a3:
            result[6] += 1
        elif 0x3400 <= code <= 0x4dbf or 0x4e00 <= code <= 0x9fff:
            result[7] += 1
        elif 0x3040 <= code <= 0x30ff:
            result[8] += 1
        elif code <= 0x7ff:
            result[9] += 1
        elif code <= 0xffff:
            result[10] += 1
        else:
            result[11] += 1
        prev = char
    return result


def main():
    def read_at_revision(name):
        return subprocess.check_output(["git", "show", f"{CORPUS_REVISION}:{name}"]).decode()
    training_files = [read_at_revision(name) for name in CORPUS_PATHS]
    held_out_files = [read_at_revision(name) for name in HELD_OUT_PATHS]
    samples = list(EXTRAS)
    for source in training_files:
        lines = source.splitlines(keepends=True)
        samples.extend("".join(lines[i:i+8]) for i in range(0, len(lines), 8))
    samples = [text for text in samples if text.strip()]
    matrix = np.array([features(text) for text in samples])
    fixtures = json.loads((HERE / "held-out.json").read_text())
    counts = {}
    all_weights = []
    byte_densities = []
    errors = np.zeros((2, 3), dtype=int)
    for profile in ["o200k_base", "cl100k_base", *MODELS]:
        encode = encoder(profile)
        y = np.array([len(encode(s)) for s in samples])
        # Fit proportional errors so large source files cannot drown out short probes.
        fit = lsq_linear(matrix / y[:, None], np.ones(len(y)), bounds=(0.02, 4))
        weights = np.rint(fit.x * 100).astype(int)
        all_weights.append(weights)
        counts[profile] = [len(encode(s)) for s in fixtures]
        file_counts = [len(encode(source)) for source in training_files]
        code_density = sum(len(s.encode()) for s in training_files[1:]) / sum(file_counts[1:])
        prose_density = len(training_files[0].encode()) / file_counts[0]
        byte_densities.append([code_density, prose_density])
        print(profile, weights.tolist(), "planning bytes/token", round(code_density, 2), round(prose_density, 2))
        for i, cases in enumerate((fixtures, held_out_files)):
            for source in cases:
                actual = len(encode(source))
                baseline = math.ceil(len(regex.findall(r"\X", source)) / 4)
                estimate = math.ceil(features(source) @ weights / 100)
                errors[i] += [abs(baseline - actual), abs(estimate - actual), actual]
    print("multilingual (column medians)", np.rint(np.median(all_weights, axis=0)).astype(int).tolist())
    print("multilingual planning bytes/token", np.median(byte_densities, axis=0).round(2).tolist())
    for label, (old, new, total) in zip(("held-out snippets", "held-out complete files"), errors):
        print(f"{label}: |error| {old} -> {new}, reference total {total}, WAPE {old/total:.1%} -> {new/total:.1%}")
    expected = HERE / "reference-counts.json"
    if os.environ.get("WRITE_REFERENCE_COUNTS") == "1":
        expected.write_text(json.dumps(counts, indent=2) + "\n")
    elif counts != json.loads(expected.read_text()):
        raise SystemExit("Held-out reference counts changed")


if __name__ == "__main__":
    main()
