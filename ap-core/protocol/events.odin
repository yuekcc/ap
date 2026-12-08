package protocol

import "core:encoding/json"

// 一行 transcript + 解析出的信封字段。引擎与输出层用这个类型转发事件。
Transcript_Event :: struct {
	v:    int,
	seq:  int,
	ts:   i64,
	type: string,
	line: string,
}

// ---- 类型化 transcript 事件 ----
// 引擎写 transcript、前端历史重建都按这些结构 unmarshal。

Session_Start_Event :: struct {
	using header: Event_Header,
	session_id:          string,
	content:             string,
	role:                string,
	cwd:                 string,
	model:               string,
	provider:            string,
	agent_name:          string,
	resumed_from:        Maybe(string),
	tools:               Maybe([]string) `json:"tools"`,
	content_ref:         Maybe(string) `json:"content_ref,omitempty"`,
	content_bytes:       Maybe(int)    `json:"content_bytes,omitempty"`,
}

Session_End_Event :: struct {
	using header: Event_Header,
	reason: string,
	usage:  Usage,
}

User_Message_Event :: struct {
	using header: Event_Header,
	content: string,
}

Turn_Start_Event :: struct {
	using header: Event_Header,
	turn: int,
}

Turn_End_Event :: struct {
	using header: Event_Header,
	turn:        int,
	stop_reason: string,
	usage:       Usage,
	// 本 turn 最后一次 step 的上下文预算快照；预算关闭时为 null。
	context_info: Maybe(Turn_Context) `json:"context"`,
}

// turn_end.context：只用于观测，不进入 messages。
Turn_Context :: struct {
	estimated_tokens:    int `json:"estimated_tokens"`,
	limit_tokens:        int `json:"limit_tokens"`,
	elided_results:      int `json:"elided_results"`,
	elided_bytes:        int `json:"elided_bytes"`,
	calibration_percent: int `json:"calibration_percent"`,
}

Step_Start_Event :: struct {
	using header: Event_Header,
	step: int,
}

// context_warning：估算达到告警水位时写一条，提醒调用方考虑手动交接。
// 它只追加，不改写历史事件；投影时被忽略（它不是 message）。
Context_Warning_Event :: struct {
	using header: Event_Header,
	turn:             int `json:"turn"`,
	step:             int `json:"step"`,
	estimated_tokens: int `json:"estimated_tokens"`,
	limit_tokens:     int `json:"limit_tokens"`,
	percent:          int `json:"percent"`,
}

Message_Start_Event :: struct {
	using header: Event_Header,
	message_id: string,
	role:       string,
	model:      string,
}

Content_Block :: struct {
	type:          string,
	text:          Maybe(string) `json:"text,omitempty"`,
	text_ref:      Maybe(string) `json:"text_ref,omitempty"`,
	text_bytes:    Maybe(int)    `json:"text_bytes,omitempty"`,
	text_preview:  Maybe(string) `json:"text_preview,omitempty"`,
	id:            Maybe(string) `json:"id,omitempty"`,
	name:          Maybe(string) `json:"name,omitempty"`,
	input:         json.Value    `json:"input,omitempty"`,
	input_ref:     Maybe(string) `json:"input_ref,omitempty"`,
	input_bytes:   Maybe(int)    `json:"input_bytes,omitempty"`,
	input_preview: Maybe(string) `json:"input_preview,omitempty"`,
}

Message_End_Event :: struct {
	using header: Event_Header,
	message_id:  string,
	role:        string,
	content:     []Content_Block,
	stop_reason: string,
	usage:       Maybe(Usage),
	reasoning:   Maybe(string) `json:"reasoning"`,
	// Messages API 的 thinking 签名。回传给服务端时与 reasoning 一起组成
	// thinking 块；没有推理内容时为 null。
	reasoning_signature: Maybe(string) `json:"reasoning_signature"`,
}

Tool_Execution_Start_Event :: struct {
	using header: Event_Header,
	tool_call_id: string,
	name:         string,
	args:         json.Value    `json:"args,omitempty"`,
	args_ref:     Maybe(string) `json:"args_ref,omitempty"`,
	args_bytes:   Maybe(int)    `json:"args_bytes,omitempty"`,
	args_preview: Maybe(string) `json:"args_preview,omitempty"`,
}

// Tool_Image_Ref 指向工具结果里的图片 blob。图片二进制与文本一样先写 blob
// 再引用；mime_type 只存在事件里，blob 本身不带元数据。
Tool_Image_Ref :: struct {
	name:      string `json:"name,omitempty"`,
	mime_type: string `json:"mime_type"`,
	ref:       string `json:"ref"`,
	bytes:     int    `json:"bytes"`,
}

Tool_Execution_End_Event :: struct {
	using header: Event_Header,
	tool_call_id:    string,
	ok:              bool,
	content:         Maybe(string) `json:"content"`,
	content_ref:     Maybe(string) `json:"content_ref,omitempty"`,
	content_bytes:   Maybe(int)    `json:"content_bytes,omitempty"`,
	content_preview: Maybe(string) `json:"content_preview,omitempty"`,
	images:          []Tool_Image_Ref `json:"images,omitempty"`,
	error:           Maybe(string) `json:"error"`,
	duration_ms:     Maybe(int)    `json:"duration_ms"`,
	exit_code:       Maybe(int)    `json:"exit_code"`,
	metadata:        json.Value    `json:"metadata"`,
}

Error_Event :: struct {
	using header: Event_Header,
	scope:     string,
	kind:      Maybe(string) `json:"kind"`,
	message:   string,
	retryable: bool,
	attempt:   int,
}

Cancel_Event :: struct {
	using header: Event_Header,
	scope:     string,
	target_id: Maybe(string) `json:"target_id"`,
}

// handoff：把当前 context 压缩成交接文档的一次模型调用的产物。
// 它只追加，不改写任何历史事件；投影时被忽略（它不是 message）。
Handoff_Event :: struct {
	using header: Event_Header,
	reason:          string,
	content:         string        `json:"content"`,
	content_ref:     Maybe(string) `json:"content_ref,omitempty"`,
	content_bytes:   Maybe(int)    `json:"content_bytes,omitempty"`,
	content_preview: Maybe(string) `json:"content_preview,omitempty"`,
	usage:           Maybe(Usage)  `json:"usage"`,
	source_events:   int           `json:"source_events"`,
}

// session_title：一次标题生成调用的产物。侧栏的会话标题读最后一条。
// 它只追加，不改写任何历史事件；投影时被忽略（它不是 message）。
Session_Title_Event :: struct {
	using header: Event_Header,
	title: string       `json:"title"`,
	// 生成标题那次调用的用量；计入 session_end.usage。
	usage: Maybe(Usage) `json:"usage"`,
}

// ---- 前端宽松事件 ----

Tool_Call_Delta :: struct {
	index:      int    `json:"index"`,
	id:         string `json:"id"`,
	name:       string `json:"name"`,
	args_delta: string `json:"args_delta"`,
}

Delta :: struct {
	text:      Maybe(string)          `json:"text"`,
	reasoning: Maybe(string)          `json:"reasoning"`,
	tool_call: Maybe(Tool_Call_Delta) `json:"tool_call"`,
}

// stream-json 的 transcript/stream 事件在客户端里共用一个宽松结构。
// content 在不同事件里可能是 string、array 或 null，所以用 json.Value 承载。
Stream_Event :: struct {
	using _: Event_Header,

	session_id: string `json:"session_id"`,

	role:       string `json:"role"`,
	message_id: string `json:"message_id"`,
	model:      string `json:"model"`,
	delta:      Delta  `json:"delta"`,

	content:     json.Value    `json:"content"`,
	stop_reason: string        `json:"stop_reason"`,
	usage:       Usage         `json:"usage"`,
	reasoning:   Maybe(string) `json:"reasoning"`,

	tool_call_id: string        `json:"tool_call_id"`,
	name:         string        `json:"name"`,
	args:         json.Value    `json:"args"`,
	args_ref:     Maybe(string) `json:"args_ref"`,
	args_bytes:   Maybe(int)    `json:"args_bytes"`,
	args_preview: Maybe(string) `json:"args_preview"`,

	ok:              bool          `json:"ok"`,
	content_ref:     Maybe(string) `json:"content_ref"`,
	content_bytes:   Maybe(int)    `json:"content_bytes"`,
	content_preview: Maybe(string) `json:"content_preview"`,
	error:           Maybe(string) `json:"error"`,
	duration_ms:     Maybe(int)    `json:"duration_ms"`,
	exit_code:       Maybe(int)    `json:"exit_code"`,

	scope:     string        `json:"scope"`,
	kind:      Maybe(string) `json:"kind"`,
	message:   string        `json:"message"`,
	retryable: bool          `json:"retryable"`,
	attempt:   int           `json:"attempt"`,

	target_id: Maybe(string) `json:"target_id"`,
	reason:    string        `json:"reason"`,
	chunk:     string        `json:"chunk"`,
	title:     string        `json:"title"`,

	turn: int `json:"turn"`,
	step: int `json:"step"`,

	estimated_tokens: int `json:"estimated_tokens"`,
	limit_tokens:     int `json:"limit_tokens"`,
	percent:          int `json:"percent"`,
}
