"""QR size and config-preservation checks."""
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest


@unittest.skipUnless(shutil.which("qrencode"), "qrencode is needed for the QR size check")
class QRTests(unittest.TestCase):
    def test_config_qr_keeps_values_and_download_qr_is_smaller(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            client = root / "ali.conf"
            config = ("[Interface]\nPrivateKey = " + "A" * 43 + "=\nAddress = 10.68.68.2/32\nDNS = 1.1.1.1\nMTU = 1280\n"
                      "Jc = 4\nJmin = 50\nJmax = 100\nS1 = 42\nS2 = 38\nH1 = 100000001\nH2 = 200000002\nH3 = 300000003\nH4 = 400000004\n"
                      "\n[Peer]\nPublicKey = " + "B" * 43 + "=\nPresharedKey = " + "C" * 43 +
                      "=\nEndpoint = game.example.com:41234\nAllowedIPs = 0.0.0.0/0, ::/0\nPersistentKeepalive = 25\n")
            client.write_text(config, encoding="utf-8")
            command = 'source "$1"; CLIENTS_DIR=$2; NAME=ali; qrencode() { cat; }; cmd_qr'
            compact = subprocess.run(["bash", "-c", command, "qr-test", str(Path(__file__).resolve().parents[1] / "game-setup.sh"),
                                      str(root)], check=True, capture_output=True, text=True).stdout
            expected = [line.replace(" = ", "=").replace(", ", ",") for line in config.splitlines() if line]
            self.assertEqual(compact.splitlines(), expected)
            self.assertEqual(client.read_text(), config)

            def width(payload):
                result = subprocess.run(["qrencode", "-t", "SVG", "-s", "1", "-m", "4", "-l", "L"],
                                        input=payload, text=True, check=True, capture_output=True).stdout
                return int(re.search(r'width="(\d+)"', result).group(1))

            download = "https://game.example.com:50000/ali/" + "X" * 43 + ".conf"
            self.assertLessEqual(width(compact), width(config))
            self.assertLess(width(download), width(compact))


if __name__ == "__main__":
    unittest.main()
