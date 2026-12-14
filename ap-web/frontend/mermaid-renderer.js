// 图表渲染器（pele）：把 Mermaid 语法同步渲染成 SVG。单独打包成 dist/diagram.js，
// 由 mermaid-blocks.js 在第一次出现图表时按需加载：图表库仍有几百 KB，不能跟着
// app.js 每次打开页面都解析。
import { render as renderDiagram } from "pele";

// pele 默认只放行 http/https/mailto/tel 链接；rel 与 Markdown 外链保持一致。
const LINK_REL = "noopener noreferrer";

export function render(source) {
	return renderDiagram(source, { linkRel: LINK_REL }).svg;
}
