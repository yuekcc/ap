// 图表占位块的纯逻辑：源码读取、渲染器地址、渲染结果的安全边界。
// DOM 渲染和 MutationObserver 不在 Node 里测，由浏览器里的人工验证覆盖。
import test from "node:test";
import assert from "node:assert/strict";

import {
	DIAGRAM_SCRIPT_PATH,
	mermaidSource,
	watchMermaid,
} from "./mermaid-blocks.js";
import { render } from "./mermaid-renderer.js";

test("图表源码从占位块的 code 里读", () => {
	const block = {
		querySelector: (selector) =>
			selector === "code" ? { textContent: "flowchart LR\n  A --> B" } : null,
	};
	assert.equal(mermaidSource(block), "flowchart LR\n  A --> B");
	assert.equal(mermaidSource(null), "");
	assert.equal(mermaidSource({ querySelector: () => null }), "");
});

test("渲染器把 Mermaid 源码渲染成 SVG", () => {
	const svg = render("flowchart LR\n  A[Start] --> B{Works?}");
	assert.match(svg, /^<svg /);
	assert.match(svg, /<\/svg>$/);
	assert.match(svg, /Start/);
});

test("图表标签里的 HTML 不会写进 DOM", () => {
	const svg = render('flowchart LR\n  A["<script>alert(1)</script>"] --> B');
	assert.ok(!svg.includes("<script"), "script in diagram label must not survive");
	assert.match(svg, />alert\(1\)</);
});

test("危险协议的链接不会变成可点的 href", () => {
	const svg = render('flowchart LR\n  A[点我] --> B\n  click A "javascript:alert(1)"');
	assert.ok(!/href="javascript:/i.test(svg), "javascript: href must not survive");
});

test("语法错误抛出带行号的错误", () => {
	assert.throws(() => render("flowchart LR\n  A -->"), /Parse error on line 2/);
});

test("渲染器由 /diagram.js 按需加载", () => {
	assert.equal(DIAGRAM_SCRIPT_PATH, "/diagram.js");
});

test("没有 DOM 时 watchMermaid 返回空操作", () => {
	const stop = watchMermaid(null);
	assert.equal(typeof stop, "function");
	assert.doesNotThrow(stop);
});
