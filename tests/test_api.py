"""API + script assembly tests.  run with: make test-py"""

from __future__ import annotations

import importlib
import os
import re
import subprocess
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

ROOT = Path(__file__).resolve().parent.parent
SCRIPTS = ROOT / "scripts"
EXPECTED = {"sysinfo", "storage", "memory", "cpu-load", "gpu-load", "nvidia-gpu", "all"}


@pytest.fixture
def client(monkeypatch):
    monkeypatch.delenv("AUTH_TOKEN", raising=False)
    monkeypatch.delenv("PUBLIC_BASE_URL", raising=False)
    import app.main as main

    importlib.reload(main)
    return TestClient(main.app)


@pytest.fixture
def auth_client(monkeypatch):
    monkeypatch.setenv("AUTH_TOKEN", "s3cret")
    import app.main as main

    importlib.reload(main)
    yield TestClient(main.app)
    monkeypatch.delenv("AUTH_TOKEN", raising=False)
    importlib.reload(main)


# ------------------------------------------------------------------ basics
def test_healthz(client):
    r = client.get("/healthz")
    assert r.status_code == 200
    body = r.json()
    assert body["ok"] is True
    assert EXPECTED.issubset(set(body["scripts"]))


def test_index_plain_for_curl(client):
    r = client.get("/", headers={"user-agent": "curl/8.4.0"})
    assert r.status_code == 200
    assert r.headers["content-type"].startswith("text/plain")
    assert "sysinfo.sh" in r.text
    assert "curl -fsSL" in r.text


def test_index_html_for_browser(client):
    r = client.get("/", headers={"accept": "text/html", "user-agent": "Mozilla/5.0"})
    assert r.headers["content-type"].startswith("text/html")
    assert "<table>" in r.text


def test_list_scripts(client):
    r = client.get("/scripts")
    assert r.status_code == 200
    body = r.json()
    names = {s["name"] for s in body["scripts"]}
    assert EXPECTED.issubset(names)
    assert body["count"] == len(body["scripts"])
    for s in body["scripts"]:
        assert s["url"].endswith(f"/{s['name']}.sh")
        assert s["run"].startswith("curl -fsSL")
        assert s["description"]


# ----------------------------------------------------------------- scripts
@pytest.mark.parametrize("name", sorted(EXPECTED))
def test_script_is_served_and_assembled(client, name):
    r = client.get(f"/{name}.sh")
    assert r.status_code == 200
    assert r.headers["content-type"].startswith("text/plain")
    assert r.headers["cache-control"] == "no-store, max-age=0"
    body = r.text
    # library was inlined, placeholders substituted
    assert "#@include" not in body
    assert "@@BASE_URL@@" not in body
    assert "@@VERSION@@" not in body
    assert "t_end()" in body, "library not injected"
    assert body.startswith("#!/bin/sh")
    assert 'OS_BASE_URL="http://testserver"' in body


def test_bare_name_also_works(client):
    assert client.get("/sysinfo").text == client.get("/sysinfo.sh").text


def test_library_is_not_served(client):
    assert client.get("/_lib.sh").status_code == 404
    assert client.get("/_lib").status_code == 404


def test_unknown_script_404(client):
    r = client.get("/nope.sh")
    assert r.status_code == 404
    assert "unknown script" in r.json()["detail"]


@pytest.mark.parametrize(
    "path", ["/..%2f..%2fetc%2fpasswd", "/../etc/passwd", "/etc/passwd", "/sysinfo.sh.bak"]
)
def test_traversal_and_junk_rejected(client, path):
    assert client.get(path).status_code in (404, 400, 307)


def test_query_params_become_shell_defaults(client):
    body = client.get("/cpu-load.sh?duration=123&threads=4").text
    assert "DURATION=${DURATION:-123}" in body
    assert "THREADS=${THREADS:-4}" in body


def test_unknown_or_unsafe_params_ignored(client):
    body = client.get("/cpu-load.sh?evil=%3Brm%20-rf%20%2F&duration=9%3Bid").text
    prelude = [l for l in body.splitlines() if l.startswith(("DURATION=$", "EVIL", "evil"))]
    # the shell default in the script body stays, nothing is injected from the URL
    assert prelude == ["DURATION=${DURATION:-60}"], prelude
    assert "9;id" not in body
    assert ";rm -rf /" not in body


def test_base_url_follows_forwarded_headers(client):
    body = client.get(
        "/sysinfo.sh",
        headers={"x-forwarded-proto": "https", "x-forwarded-host": "hw.example.com"},
    ).text
    assert 'OS_BASE_URL="https://hw.example.com"' in body


def test_public_base_url_override(monkeypatch):
    monkeypatch.setenv("PUBLIC_BASE_URL", "https://fixed.example.com/")
    import app.main as main

    importlib.reload(main)
    body = TestClient(main.app).get("/sysinfo.sh").text
    assert 'OS_BASE_URL="https://fixed.example.com"' in body
    monkeypatch.delenv("PUBLIC_BASE_URL")
    importlib.reload(main)


# -------------------------------------------------------------------- auth
def test_auth_required_when_token_set(auth_client):
    assert auth_client.get("/sysinfo.sh").status_code == 401
    assert auth_client.get("/scripts").status_code == 401
    assert auth_client.get("/healthz").status_code == 200  # for the healthcheck


def test_auth_accepts_query_header_and_bearer(auth_client):
    assert auth_client.get("/sysinfo.sh?t=s3cret").status_code == 200
    assert (
        auth_client.get(
            "/sysinfo.sh", headers={"authorization": "Bearer s3cret"}
        ).status_code
        == 200
    )
    assert (
        auth_client.get("/sysinfo.sh", headers={"x-auth-token": "s3cret"}).status_code
        == 200
    )
    assert auth_client.get("/sysinfo.sh?t=wrong").status_code == 401


def test_token_is_propagated_into_the_script(auth_client):
    body = auth_client.get("/all.sh?t=s3cret").text
    assert 'OS_TOKEN_Q="?t=s3cret"' in body


# ------------------------------------------------------------- shell hygiene
def test_every_script_has_metadata():
    for path in SCRIPTS.glob("*.sh"):
        if path.name.startswith("_"):
            continue
        text = path.read_text()
        assert re.search(r"^#@name\s+\S+", text, re.M), f"{path.name} lacks #@name"
        assert re.search(r"^#@description\s+\S+", text, re.M), f"{path.name} lacks #@description"
        assert "#@include _lib.sh" in text, f"{path.name} does not include the library"


@pytest.mark.parametrize(
    "name", sorted(p.name for p in SCRIPTS.glob("*.sh"))
)
def test_scripts_pass_sh_syntax_check(name):
    proc = subprocess.run(
        ["sh", "-n", str(SCRIPTS / name)], capture_output=True, text=True
    )
    assert proc.returncode == 0, proc.stderr


def test_assembled_script_passes_syntax_check(client, tmp_path):
    for name in sorted(EXPECTED):
        f = tmp_path / f"{name}.sh"
        f.write_text(client.get(f"/{name}.sh?duration=30").text)
        proc = subprocess.run(["sh", "-n", str(f)], capture_output=True, text=True)
        assert proc.returncode == 0, f"{name}: {proc.stderr}"


def test_no_placeholder_left_in_repo_scripts():
    lib = (SCRIPTS / "_lib.sh").read_text()
    assert "@@BASE_URL@@" in lib and "@@VERSION@@" in lib
    for path in SCRIPTS.glob("*.sh"):
        if path.name.startswith("_"):
            continue
        assert "@@" not in path.read_text(), f"{path.name} should not use placeholders"


def test_library_selftest_passes():
    """scripts/_lib.sh self test - table layout, statistics, parsers."""
    proc = subprocess.run(
        ["sh", str(ROOT / "tests" / "lib_selftest.sh"), str(SCRIPTS / "_lib.sh")],
        capture_output=True,
        text=True,
        cwd=ROOT,
    )
    assert proc.returncode == 0, proc.stdout + proc.stderr
    assert "all library self tests passed" in proc.stdout


def test_urls_with_a_token_are_quoted_for_the_shell(auth_client):
    """?t=... must be quoted or zsh/csh will try to glob the '?'."""
    text = auth_client.get("/?t=s3cret", headers={"user-agent": "curl/8"}).text
    assert "curl -fsSL 'http://testserver/sysinfo.sh?t=s3cret'" in text
    run = auth_client.get("/scripts?t=s3cret").json()["scripts"][0]["run"]
    assert run.startswith("curl -fsSL '")


def test_urls_without_a_token_are_bare(client):
    text = client.get("/", headers={"user-agent": "curl/8"}).text
    assert "curl -fsSL http://testserver/sysinfo.sh | sudo sh" in text


def test_cols_can_be_set_from_the_url(client):
    body = client.get("/sysinfo.sh?cols=200").text
    assert "COLS=${COLS:-200}" in body


def test_memory_query_params(client):
    body = client.get("/memory.sh?mem_pct=80&passes=2&fade=10&mem_load=0&duration=180").text
    assert "MEM_PCT=${MEM_PCT:-80}" in body
    assert "PASSES=${PASSES:-2}" in body
    assert "FADE=${FADE:-10}" in body
    assert "MEM_LOAD=${MEM_LOAD:-0}" in body
    assert "DURATION=${DURATION:-180}" in body


def test_memory_embedded_c_compiles_and_passes_self_test(tmp_path):
    """Extract osmemtest.c from scripts/memory.sh, compile with -Wall -Wextra -Werror,
    and run --test, --bench, and --burn on a small buffer."""
    src_text = (SCRIPTS / "memory.sh").read_text(encoding="utf-8")
    m = re.search(r"<<'MEMEOF'\n(.*?)\nMEMEOF", src_text, re.S)
    assert m, "could not find embedded C source (MEMEOF) in scripts/memory.sh"
    c_file = tmp_path / "osmemtest.c"
    bin_file = tmp_path / "osmemtest"
    c_file.write_text(m.group(1), encoding="utf-8")

    cc = subprocess.run(
        ["cc", "-O2", "-pthread", "-Wall", "-Wextra", "-Werror", "-o", str(bin_file), str(c_file)],
        capture_output=True,
        text=True,
    )
    assert cc.returncode == 0, cc.stderr

    t_res = subprocess.run([str(bin_file), "--test", "32", "2", "1", "0"], capture_output=True, text=True)
    assert t_res.returncode == 0, t_res.stdout + t_res.stderr
    assert "ALLOC 32 " in t_res.stdout
    for expected_pass in (
        "address-own",
        "address-inv",
        "solid-zeros",
        "solid-ones",
        "checkerboard-55-inv",
        "checkerboard-AA-inv",
        "checkerboard-55-chk",
        "walking-ones",
        "walking-zeros",
        "byte-subword",
        "prng-movinv-fwd",
        "prng-movinv-rev",
        "modulo-20",
        "rowhammer-fade",
    ):
        assert f"PASS {expected_pass} 0 " in t_res.stdout, f"missing/failed pass {expected_pass}:\n{t_res.stdout}"
    assert "TOTAL_ERR 0" in t_res.stdout

    b_res = subprocess.run([str(bin_file), "--bench", "24", "2"], capture_output=True, text=True)
    assert b_res.returncode == 0, b_res.stdout + b_res.stderr
    for metric in ("copy", "scale", "add", "triad", "latency"):
        assert f"BENCH {metric} " in b_res.stdout

    burn_res = subprocess.run([str(bin_file), "--burn", "24", "2", "2"], capture_output=True, text=True)
    assert burn_res.returncode == 0, burn_res.stdout + burn_res.stderr
    assert "BURN mib=24 " in burn_res.stdout
    assert "errors=0" in burn_res.stdout


def _make_ddr4_xmp2_spd() -> bytes:
    """Craft a valid 512-byte DDR4 SPD blob with XMP 2.0 (G.Skill / Samsung B-die,
    JEDEC 2133 CL15-15-15-36, XMP 2.0 3200 CL14-14-14-34 @ 1.35V)."""
    b = bytearray(512)
    b[2] = 0x0C       # DDR4
    b[12] = (1 << 3) | 1  # 2Rx8 (Dual Rank x8)
    b[13] = 0x03      # 64-bit bus, no ECC
    # JEDEC base: 2133 MT/s (tCK = 937 ps = 8*125 - 63)
    b[18] = 8
    b[125] = (-63) & 0xFF
    # tAA = 14062 ps (~15 cycles @ 937ps -> 113*125 - 63 = 14062)
    b[24] = 113; b[123] = (-63) & 0xFF
    b[25] = 113; b[122] = (-63) & 0xFF
    b[26] = 113; b[121] = (-63) & 0xFF
    # tRAS = 33750 ps (270 * 125 = 0x10E -> 36 cycles)
    b[27] = 0x01; b[28] = 0x0E
    # Module Manufacturer: G.Skill (bank 4, id 0xCD -> 0x04, 0xCD)
    b[320] = 0x04; b[321] = 0xCD
    # Mfg Date: 2023 week 42 (BCD)
    b[323] = 0x23; b[324] = 0x42
    # Serial: DE AD BE EF
    b[325:329] = bytes([0xDE, 0xAD, 0xBE, 0xEF])
    # Part Number
    pn = b"F4-3200C14-16GVK".ljust(20, b" ")
    b[329:349] = pn
    # DRAM Die Manufacturer: Samsung (bank 0, id 0xCE -> 0x80, 0xCE)
    b[350] = 0x80; b[351] = 0xCE
    # XMP 2.0 header at 384
    b[384] = 0x0C; b[385] = 0x4A
    b[386] = 0x01     # Profile 1 enabled
    b[387] = 0x20     # XMP 2.0
    po = 393
    b[po + 0] = 0x80 | 35  # 1.35 V
    # 3200 MT/s: tCK = 625 ps (5 * 125)
    b[po + 3] = 5; b[po + 38] = 0
    # CL14-14-14-34: 14*625 = 8750 ps (70*125), 34*625 = 21250 ps (170*125)
    b[po + 8] = 70; b[po + 37] = 0
    b[po + 9] = 70; b[po + 36] = 0
    b[po + 10] = 70; b[po + 35] = 0
    b[po + 11] = 0x00; b[po + 12] = 170
    return bytes(b)


def _make_ddr5_xmp3_expo_spd() -> bytes:
    """Craft a valid 1024-byte DDR5 SPD blob with XMP 3.0 AND AMD EXPO
    (Corsair / SK Hynix die, JEDEC 4800 CL40-39-39-77, XMP3 & EXPO 6000 CL30-36-36-76 @ 1.35V)."""
    b = bytearray(1024)
    b[2] = 0x12       # DDR5
    b[6] = 1 << 5     # x8 I/O width
    b[234] = 0 << 3   # 1R (Single Rank)
    # JEDEC 4800 MT/s: tCK = 416 ps (0x01A0)
    b[20:22] = (416).to_bytes(2, "little")
    b[30:32] = (16640).to_bytes(2, "little")  # CL40
    b[32:34] = (16224).to_bytes(2, "little")  # tRCD 39
    b[34:36] = (16224).to_bytes(2, "little")  # tRP 39
    b[36:38] = (32000).to_bytes(2, "little")  # tRAS 77
    # Module Manufacturer: Corsair (bank 2, id 0x9E -> 0x02, 0x9E)
    b[512] = 0x02; b[513] = 0x9E
    b[515] = 0x25; b[516] = 0x12  # 2025-W12
    b[517:521] = bytes([0x11, 0x22, 0x33, 0x44])
    b[521:551] = b"CMK32GX5M2B6000Z30".ljust(30, b" ")
    # DRAM Die Manufacturer: SK Hynix (bank 0, id 0xAD -> 0x80, 0xAD)
    b[552] = 0x80; b[553] = 0xAD
    # XMP 3.0 header at 640
    b[640] = 0x0C; b[641] = 0x4A
    b[642] = 0x30     # XMP 3.0
    b[643] = 0x01     # Profile 1 enabled
    b[654:670] = b"XMP-6000".ljust(16, b"\x00")
    po = 704
    b[po + 1] = (1 << 5) | 7                  # 1.35 V
    b[po + 5:po + 7]   = (333).to_bytes(2, "little")    # 6000 MT/s
    b[po + 13:po + 15] = (10000).to_bytes(2, "little")  # CL30
    b[po + 15:po + 17] = (12000).to_bytes(2, "little")  # tRCD 36
    b[po + 17:po + 19] = (12000).to_bytes(2, "little")  # tRP 36
    b[po + 19:po + 21] = (25333).to_bytes(2, "little")  # tRAS 76
    # AMD EXPO block at 832
    b[832:836] = b"EXPO"
    b[836] = 0x10     # EXPO 1.0
    b[837] = 0x01     # Profile 1 enabled
    ep = 838
    b[ep + 0] = (1 << 5) | 7                  # 1.35 V
    b[ep + 4:ep + 6]   = (333).to_bytes(2, "little")    # 6000 MT/s
    b[ep + 6:ep + 8]   = (10000).to_bytes(2, "little")  # CL30
    b[ep + 8:ep + 10]  = (12000).to_bytes(2, "little")  # tRCD 36
    b[ep + 10:ep + 12] = (12000).to_bytes(2, "little")  # tRP 36
    b[ep + 12:ep + 14] = (25333).to_bytes(2, "little")  # tRAS 76
    return bytes(b)


def test_memory_script_end_to_end_with_mock_hw(client, tmp_path):
    """Run assembled memory.sh end-to-end against mocked DMI, DDR4/DDR5 SPD EEPROMs,
    EDAC, DIMM/CPU hwmon sensors, and fake /proc/meminfo."""
    script_path = tmp_path / "memory.sh"
    script_path.write_text(client.get("/memory.sh").text, encoding="utf-8")

    # Mock /proc/meminfo (64 MiB available so allocation stays tiny & fast in tests)
    fake_proc = tmp_path / "proc"
    fake_proc.mkdir()
    (fake_proc / "meminfo").write_text(
        "MemTotal:         131072 kB\n"
        "MemFree:           65536 kB\n"
        "MemAvailable:      65536 kB\n"
        "Cached:            16384 kB\n"
        "SwapTotal:             0 kB\n"
        "SwapFree:              0 kB\n",
        encoding="utf-8",
    )

    # Mock /sys tree (EDAC + DIMM jc42 thermal sensor + coretemp CPU sensor)
    fake_sys = tmp_path / "sys"
    (fake_sys / "devices/system/edac/mc/mc0").mkdir(parents=True)
    (fake_sys / "devices/system/edac/mc/mc0/ce_count").write_text("0\n")
    (fake_sys / "devices/system/edac/mc/mc0/ue_count").write_text("0\n")
    (fake_sys / "class/hwmon/hwmon0").mkdir(parents=True)
    (fake_sys / "class/hwmon/hwmon0/name").write_text("coretemp\n")
    (fake_sys / "class/hwmon/hwmon0/temp1_label").write_text("Package id 0\n")
    (fake_sys / "class/hwmon/hwmon0/temp1_input").write_text("54000\n")
    (fake_sys / "class/hwmon/hwmon1").mkdir(parents=True)
    (fake_sys / "class/hwmon/hwmon1/name").write_text("spd5118\n")
    (fake_sys / "class/hwmon/hwmon1/temp1_label").write_text("DIMM A2\n")
    (fake_sys / "class/hwmon/hwmon1/temp1_input").write_text("42500\n")

    # Mock SPD EEPROM blobs (both DDR4 XMP 2.0 and DDR5 XMP 3.0 + AMD EXPO)
    spd_dir = tmp_path / "spd"
    spd_dir.mkdir()
    (spd_dir / "0-0050").write_bytes(_make_ddr4_xmp2_spd())
    (spd_dir / "0-0052").write_bytes(_make_ddr5_xmp3_expo_spd())

    # Fake dmidecode in PATH
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    fake_dmi = fake_bin / "dmidecode"
    fake_dmi.write_text(
        "#!/bin/sh\n"
        'if [ "$2" = "16" ]; then\n'
        "cat <<'EOF'\n"
        "Handle 0x0010, DMI type 16, 23 bytes\n"
        "Physical Memory Array\n"
        "\tMaximum Capacity: 128 GB\n"
        "\tError Correction Type: None\n"
        "\tNumber Of Devices: 4\n"
        "EOF\n"
        'elif [ "$2" = "17" ]; then\n'
        "cat <<'EOF'\n"
        "Handle 0x0011, DMI type 17, 92 bytes\n"
        "Memory Device\n"
        "\tTotal Width: 64 bits\n"
        "\tData Width: 64 bits\n"
        "\tSize: 16 GB\n"
        "\tForm Factor: DIMM\n"
        "\tLocator: DIMM_A2\n"
        "\tBank Locator: P0 CHANNEL A\n"
        "\tType: DDR5\n"
        "\tType Detail: Synchronous Unbuffered (Unregistered)\n"
        "\tSpeed: 4800 MT/s\n"
        "\tManufacturer: 029E\n"
        "\tSerial Number: 11223344\n"
        "\tAsset Tag: Not Specified\n"
        "\tPart Number: CMK32GX5M2B6000Z30\n"
        "\tRank: 1\n"
        "\tConfigured Memory Speed: 6000 MT/s\n"
        "\tConfigured Voltage: 1.35 V\n"
        "\n"
        "Handle 0x0012, DMI type 17, 92 bytes\n"
        "Memory Device\n"
        "\tTotal Width: 64 bits\n"
        "\tData Width: 64 bits\n"
        "\tSize: 16 GB\n"
        "\tForm Factor: DIMM\n"
        "\tLocator: DIMM_B2\n"
        "\tBank Locator: P0 CHANNEL B\n"
        "\tType: DDR5\n"
        "\tType Detail: Synchronous Unbuffered (Unregistered)\n"
        "\tSpeed: 4800 MT/s\n"
        "\tManufacturer: 029E\n"
        "\tSerial Number: 11223345\n"
        "\tAsset Tag: Not Specified\n"
        "\tPart Number: CMK32GX5M2B6000Z30\n"
        "\tRank: 1\n"
        "\tConfigured Memory Speed: 6000 MT/s\n"
        "\tConfigured Voltage: 1.35 V\n"
        "EOF\n"
        "fi\n",
        encoding="utf-8",
    )
    fake_dmi.chmod(0o755)

    env = os.environ.copy()
    env.update(
        {
            "PATH": f"{fake_bin}:{env.get('PATH', '')}",
            "OS_SYSFS": str(fake_sys),
            "OS_PROC": str(fake_proc),
            "OS_SPD_DIR": str(spd_dir),
            "NO_INSTALL": "1",
            "NO_COLOR": "1",
            "PLAIN": "1",
            "COLS": "160",
            "DURATION": "5",
            "BASELINE": "1",
            "FADE": "0",
            "THREADS": "2",
            "MEM_PCT": "50",
        }
    )
    res = subprocess.run(["sh", str(script_path)], capture_output=True, text=True, env=env)
    assert res.returncode == 0, res.stdout + "\nSTDERR:\n" + res.stderr
    out = res.stdout

    # 1. DMI info decoded (including JEDEC 029E -> Corsair, rank, serial, base/configured freq, voltage, width)
    assert "MEMORY MODULES (DMI / SMBIOS)" in out
    assert "None (non-ECC)" in out
    assert "Corsair" in out
    assert "1R (Single Rank)" in out
    assert "CMK32GX5M2B6000Z30" in out
    assert "11223344" in out
    assert "4800 MT/s" in out
    assert "6000 MT/s" in out
    assert "1.35 V" in out
    assert "64b" in out
    # ensure columns did not shift on empty Configured Clock Speed
    dmi_row = next(line for line in out.splitlines() if "DIMM_A2" in line and "16 GB" in line)
    assert "Corsair" in dmi_row and "CMK32GX5M2B6000Z30" in dmi_row and "11223344" in dmi_row and "1.35 V" in dmi_row and "64b" in dmi_row

    # 2. Raw SPD EEPROM decoding (DDR4 XMP 2.0 + DDR5 XMP 3.0 & AMD EXPO + DRAM die + CL timings)
    assert "SPD EEPROM (BASE JEDEC, DIE BRAND & TIMINGS)" in out
    assert "G.Skill" in out
    assert "Samsung" in out
    assert "SK Hynix" in out
    assert "2Rx8" in out
    assert "2133 MT/s (1.20 V)" in out
    assert "4800 MT/s (1.10 V)" in out
    assert "CL15-15-15-36" in out
    assert "CL40-39-39-77" in out
    assert "XMP / EXPO OVERCLOCK PROFILES (SPD)" in out
    assert "XMP 2.0 Profile 1" in out
    assert "3200 MT/s" in out
    assert "CL14-14-14-34" in out
    assert "XMP 3.0 P1 (XMP-6000)" in out
    assert "AMD EXPO 1.0 Profile 1" in out
    assert "6000 MT/s" in out
    assert "CL30-36-36-76" in out
    assert "ACTIVE (matches 6000 MT/s)" in out

    # 3. Extensive cold pattern test + bandwidth/latency + full load soak + hot re-verify + verdict
    assert "COLD PATTERN TEST RESULTS" in out
    assert "address-own" in out
    assert "checkerboard-55-inv" in out
    assert "walking-ones" in out
    assert "prng-movinv-fwd" in out
    assert "rowhammer-fade" in out
    assert "BANDWIDTH & LATENCY (MULTI-THREADED)" in out
    assert "UNDER FULL MEMORY LOAD" in out
    assert "42.5 C" in out
    assert "DIMM TEMPERATURE TIMELINE" in out
    assert "HOT VERIFICATION RESULTS" in out
    assert "PASS - 0 bit errors" in out
    assert "0 new CE / 0 UE errors" in out
    assert "@@" not in out


def test_table_width_falls_back_when_the_terminal_is_unknown():
    """No tput/stty and no COLUMNS must still give a roomy default."""
    lib = (SCRIPTS / "_lib.sh").read_text()
    assert "_w=120" in lib, "the no-terminal fallback should be wide"
    assert "stty size" in lib and "/dev/tty" in lib
