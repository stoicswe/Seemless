/*
 * vktrace-install.exe [install|uninstall]: puts VK_LAYER_SEEMLESS_trace
 * (vktrace_layer.c, embedded) in C:\Users\Public\vktrace\ and registers it
 * as an implicit Vulkan layer for the current user (HKCU), so every Vulkan
 * program this user starts loads it. `uninstall` removes the registration
 * (the files and logs stay). Unelevated; touches nothing machine-wide.
 */
#include <windows.h>
#include <stdio.h>
#include <string.h>
#include "vktrace_layer_dll.h"

#define DIR "C:\\Users\\Public\\vktrace"
#define JSON DIR "\\VK_LAYER_SEEMLESS_trace.json"
#define KEY "Software\\Khronos\\Vulkan\\ImplicitLayers"

static const char json[] =
   "{\n"
   "  \"file_format_version\": \"1.2.0\",\n"
   "  \"layer\": {\n"
   "    \"name\": \"VK_LAYER_SEEMLESS_trace\",\n"
   "    \"type\": \"GLOBAL\",\n"
   "    \"library_path\": \".\\\\vktrace-x64.dll\",\n"
   "    \"api_version\": \"1.4.340\",\n"
   "    \"implementation_version\": \"1\",\n"
   "    \"description\": \"Seemless: logs Vulkan use to C:\\\\Users\\\\Public\\\\vktrace\",\n"
   "    \"disable_environment\": { \"SEEMLESS_VKTRACE_DISABLE\": \"1\" }\n"
   "  }\n"
   "}\n";

static int write_file(const char *path, const void *data, size_t n)
{
   FILE *f = fopen(path, "wb");
   if (!f || fwrite(data, 1, n, f) != n) {
      printf("cannot write %s\n", path);
      if (f) fclose(f);
      return 0;
   }
   fclose(f);
   return 1;
}

int main(int argc, char **argv)
{
   HKEY k;
   if (argc > 1 && strcmp(argv[1], "uninstall") == 0) {
      if (RegOpenKeyExA(HKEY_CURRENT_USER, KEY, 0, KEY_SET_VALUE, &k) == ERROR_SUCCESS) {
         LONG r = RegDeleteValueA(k, JSON);
         RegCloseKey(k);
         printf("unregistered: %s\n", r == ERROR_SUCCESS ? "yes" : "was not registered");
      } else {
         printf("unregistered: was not registered\n");
      }
      return 0;
   }
   CreateDirectoryA(DIR, NULL);
   if (!write_file(DIR "\\vktrace-x64.dll", vktrace_x64_dll, vktrace_x64_dll_len) ||
       !write_file(JSON, json, sizeof json - 1))
      return 1;
   DWORD zero = 0;
   if (RegCreateKeyExA(HKEY_CURRENT_USER, KEY, 0, NULL, 0, KEY_SET_VALUE, NULL, &k, NULL) != ERROR_SUCCESS ||
       RegSetValueExA(k, JSON, 0, REG_DWORD, (const BYTE *)&zero, sizeof zero) != ERROR_SUCCESS) {
      printf("cannot register the layer in HKCU\\%s\n", KEY);
      return 1;
   }
   RegCloseKey(k);
   printf("installed %s (%u bytes) and registered it for this user; logs go to %s\n",
          DIR "\\vktrace-x64.dll", (unsigned)vktrace_x64_dll_len, DIR);
   return 0;
}
