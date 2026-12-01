package aptools

// 应用层工具配置。每个内置 Tool 的 user 指针都指向同一个 Tool_Config，
// 由 apcli 在 session 存活期间持有。

Tool_Config :: struct {
	bash_path:         string,
	tool_timeout_ms:   int,
	max_capture_bytes: int,
	image_input:       bool,
	image_max_bytes:   int,
}
