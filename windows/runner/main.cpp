#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <flutter_windows.h>
#include <windows.h>

#include "flutter_window.h"
#include "utils.h"

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");
  project.set_impeller_switch(flutter::ImpellerSwitch::Disabled);

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  int logical_width = 1000;
  int logical_height = 720;
  RECT work_area{};
  if (::SystemParametersInfoW(SPI_GETWORKAREA, 0, &work_area, 0)) {
    const POINT target_point = {static_cast<LONG>(origin.x),
                                static_cast<LONG>(origin.y)};
    HMONITOR monitor =
        ::MonitorFromPoint(target_point, MONITOR_DEFAULTTONEAREST);
    UINT dpi = ::FlutterDesktopGetDpiForMonitor(monitor);
    if (dpi > 0) {
      const double scale_factor = dpi / 96.0;
      const int max_logical_width =
          static_cast<int>((work_area.right - work_area.left) / scale_factor);
      const int max_logical_height =
          static_cast<int>((work_area.bottom - work_area.top) / scale_factor);
      if (max_logical_width > 0 && max_logical_width < logical_width) {
        logical_width = max_logical_width;
      }
      if (max_logical_height > 0 && max_logical_height < logical_height) {
        logical_height = max_logical_height;
      }
    }
  }
  Win32Window::Size size(logical_width, logical_height);
  if (!window.Create(L"rtkmanager", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}
