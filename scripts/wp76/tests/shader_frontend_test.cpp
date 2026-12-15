// WP7.10b: unit test for DXMT's DXIL front-end selection
// (src/d3d12/d3d12_shader_frontend.cpp, added by patches/dxmt-d3d12/0002).
// Run by scripts/wp76/test-shader-frontend.sh, one process per probe case
// (the probe runs once per process).
//
//   shader_frontend_test pure                   candidates, refusal, DXIL detection
//   shader_frontend_test probe <expect> <path>  probe that one candidate;
//                                               expect = airconv-absent | airconv-found |
//                                                        airconv-missing | airconv-refused
//   shader_frontend_test default                the process-wide probe (whatever is installed)
//
// No environment variable changes DXMT's behaviour (Seemless: settings live
// in the app), so the cases pass their candidate paths directly.
#include "d3d12_shader_frontend.hpp"

#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#include "log/log.hpp"

// DXMT defines one logger per module; this test is its own module.
namespace dxmt { Logger Logger::s_instance("shader_frontend_test.log"); }

using namespace dxmt;

static int failures;
#define CHECK(cond, ...)                                                                                               \
  do {                                                                                                                 \
    if (!(cond)) {                                                                                                     \
      failures++;                                                                                                      \
      printf("FAIL %s:%d: ", __FILE__, __LINE__);                                                                      \
      printf(__VA_ARGS__);                                                                                             \
      printf("\n");                                                                                                    \
    }                                                                                                                  \
  } while (0)

static std::vector<uint8_t>
container(std::vector<const char *> parts) {
  std::vector<uint8_t> c(32 + parts.size() * 4, 0);
  memcpy(c.data(), "DXBC", 4);
  uint32_t n = parts.size();
  memcpy(&c[28], &n, 4);
  for (uint32_t i = 0; i < n; i++) {
    uint32_t off = c.size();
    memcpy(&c[32 + i * 4], &off, 4);
    c.insert(c.end(), parts[i], parts[i] + 4);
    uint32_t len = 4;
    c.insert(c.end(), (uint8_t *)&len, (uint8_t *)&len + 4);
    c.insert(c.end(), 4, 0);
  }
  uint32_t total = c.size();
  memcpy(&c[24], &total, 4);
  return c;
}

static void
pure() {
  auto c = MetalShaderConverterCandidates("/A/Frameworks");
  CHECK(c.size() == 2 && c[0] == "/A/Frameworks/libmetalirconverter.dylib" &&
            c[1] == "/usr/local/lib/libmetalirconverter.dylib",
        "default candidates");
  CHECK(MetalShaderConverterCandidates("").size() == 1, "no image dir: system path only");

  CHECK(MetalShaderConverterPathRefused(
            "/Users/u/Library/Application Support/x/D3DMetal.framework/Versions/A/libmetalirconverter.dylib"),
        "D3DMetal copy refused");
  CHECK(!MetalShaderConverterPathRefused("/usr/local/lib/libmetalirconverter.dylib"), "system path allowed");

  auto dxil = container({"SFI0", "ISG1", "DXIL"});
  auto dxbc = container({"ISGN", "OSGN", "SHEX"});
  CHECK(ContainerHasDXIL(dxil.data(), dxil.size()), "DXIL part found");
  CHECK(!ContainerHasDXIL(dxbc.data(), dxbc.size()), "DXBC has none");
  CHECK(!ContainerHasDXIL(dxil.data(), 40), "truncated");
  auto bad = dxil;
  uint32_t huge = 0xfffffff0;
  memcpy(&bad[32], &huge, 4);
  CHECK(!ContainerHasDXIL(bad.data(), bad.size()), "offset out of range");
  CHECK(!ContainerHasDXIL(nullptr, 100), "null");
}

static void
report(const MetalShaderConverterProbe &p) {
  printf("probe: loaded=%d path=%s reason=%s missing=%zu frontend=%s sm=0x%02x\n", p.loaded, p.path.c_str(),
         p.reason.c_str(), p.missing.size(), DXILFrontendName(SelectedDXILFrontend()), HighestDXILShaderModel());
}

static void
default_probe() {
  auto &p = ProbeMetalShaderConverter();
  report(p);
  /* WP7.10b part 2: a usable converter is the DXIL front end, at SM 6.6;
   * without one, airconv at SM 6.1. */
  if (p.loaded) {
    CHECK(SelectedDXILFrontend() == DXILFrontend::MetalShaderConverter, "front end must be the converter");
    CHECK(HighestDXILShaderModel() == 0x66, "the converter reports SM 6.6");
  } else {
    CHECK(SelectedDXILFrontend() == DXILFrontend::Airconv, "front end must be airconv");
    CHECK(HighestDXILShaderModel() == 0x61, "airconv reports SM 6.1");
  }
}

static void
probe(const char *expect, const char *path) {
  /* Probes one candidate only; the process-wide selection is the default
   * case's business. */
  auto p = ProbeMetalShaderConverterAt({path});
  report(p);
  std::string e = expect;
  if (e == "airconv-found")
    CHECK(p.loaded && p.missing.empty(), "expected a usable converter");
  else if (e == "airconv-missing")
    CHECK(!p.loaded && !p.missing.empty() && p.reason.find("missing") == 0, "expected missing symbols");
  else if (e == "airconv-refused")
    CHECK(!p.loaded && p.reason.find("refused") == 0, "expected refusal");
  else if (e == "airconv-absent")
    CHECK(!p.loaded && p.reason == "not installed", "expected not installed, got '%s'", p.reason.c_str());
  else
    CHECK(false, "unknown expectation %s", expect);
}

int
main(int argc, char **argv) {
  if (argc >= 2 && !strcmp(argv[1], "pure"))
    pure();
  else if (argc >= 2 && !strcmp(argv[1], "default"))
    default_probe();
  else if (argc >= 4 && !strcmp(argv[1], "probe"))
    probe(argv[2], argv[3]);
  else {
    fprintf(stderr, "usage: %s pure | default | probe <expect> <path>\n", argv[0]);
    return 2;
  }
  printf("%s (%d failures)\n", failures ? "FAILED" : "PASSED", failures);
  return failures ? 1 : 0;
}
