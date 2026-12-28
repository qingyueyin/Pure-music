#include "flutter_window.h"

#include <optional>

#include <atomic>
#include <flutter/standard_method_codec.h>

// 文件作用域标志：窗口是否正在销毁。使用文件作用域以避免修改缺失的头文件。
static std::atomic<bool> g_destroying{false};

#include "flutter/generated_plugin_registrant.h"
#include "taskbar_thumbnail.h"
#include "utils.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  // 尽早注册自定义消息，避免第二个实例的消息落到 DefWindowProc 被丢弃。
  show_request_message_ =
      ::RegisterWindowMessageW(L"PureMusic.ShowExistingWindow");

  // 确保在创建时清除正在销毁标志。
  g_destroying.store(false);

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());
  taskbar_thumbnail_ = std::make_unique<TaskbarThumbnail>(
      flutter_controller_->engine()->messenger(), GetHandle());

  // 已有实例被第二次启动唤醒时，原生恢复窗口，Dart 侧负责托盘显示。
  single_instance_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "pure_music/single_instance",
          &flutter::StandardMethodCodec::GetInstance());

  // 息屏唤醒不会改变焦点和可见性，Dart 侧收不到任何事件，需要原生转告。
  display_wake_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "pure_music/display_wake",
          &flutter::StandardMethodCodec::GetInstance());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  // 标记正在销毁，防止后续消息进入 Flutter 回调。
  g_destroying.store(true);
  single_instance_channel_.reset();
  display_wake_channel_.reset();

  taskbar_thumbnail_.reset();
  if (flutter_controller_) {
    // 在销毁前延迟以确保任何待处理的回调完成
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

void FlutterWindow::HandleShowRequest() {
  const HWND window = GetHandle();
  if (window == nullptr) {
    return;
  }
  if (::IsIconic(window)) {
    ::ShowWindow(window, SW_RESTORE);
  }
  if (::IsWindowVisible(window)) {
    ::SetForegroundWindow(window);
  } else {
    // 启动中或藏在托盘时原生不显示，交给 Dart 侧处理。
    AppendRunnerLog(L"ShowExistingWindow|window not visible");
  }
  if (single_instance_channel_) {
    single_instance_channel_->InvokeMethod(
        "show", std::make_unique<flutter::EncodableValue>());
  }
}

void FlutterWindow::NotifyDisplayWake() {
  if (g_destroying.load() || !flutter_controller_) {
    return;
  }
  // 最小化或藏在托盘时窗口表面没有意义，强制重绘只会让隐藏的窗口再画一帧，
  // Dart 侧的排帧门闩也不该被翻开。恢复可见由 restore/show 路径负责补帧。
  const HWND window = GetHandle();
  if (window == nullptr || ::IsIconic(window) ||
      !::IsWindowVisible(window)) {
    return;
  }
  flutter_controller_->ForceRedraw();
  if (display_wake_channel_) {
    display_wake_channel_->InvokeMethod(
        "wake", std::make_unique<flutter::EncodableValue>());
  }
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (taskbar_thumbnail_) {
    const std::optional<LRESULT> result =
        taskbar_thumbnail_->HandleMessage(message, wparam, lparam);
    if (result) {
      return *result;
    }
  }
  if (show_request_message_ != 0 && message == show_request_message_) {
    HandleShowRequest();
    return 0;
  }

  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (!g_destroying.load() && flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      if (!g_destroying.load() && flutter_controller_) {
        flutter_controller_->engine()->ReloadSystemFonts();
      }
      break;
    // 显示器休眠/唤醒、分辨率或刷新率变化：引擎的排帧请求可能被平台丢掉，
    // 表现为窗口还在但画面冻结，这里补一次重绘并让 Dart 复位排帧状态。
    case WM_POWERBROADCAST:
      if (wparam == PBT_APMRESUMEAUTOMATIC ||
          wparam == PBT_APMRESUMESUSPEND) {
        NotifyDisplayWake();
      }
      break;
    case WM_DISPLAYCHANGE:
      NotifyDisplayWake();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
