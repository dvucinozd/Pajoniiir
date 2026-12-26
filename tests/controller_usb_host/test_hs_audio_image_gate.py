"""Execute the production gate that releases deferred HS audio."""
from pathlib import Path
import os
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
source = (root / 'firmware/p4-core/components/controller_usb_host/controller_usb_host.c').read_text(encoding='utf-8')
start = source.index('static bool hs_audio_image_ready(')
end = source.index('#endif', start)
assert source.count('hs_audio_image_ready(image_rc, image_state)') == 1, 'deferred start bypasses the gate'
code = r'''
#include <assert.h>
#include <stdbool.h>
typedef int esp_err_t;
enum { ESP_FAIL = -1, ESP_OK = 0, ESP_ERR_INVALID_ARG = 0x102,
       ESP_ERR_NOT_FOUND = 0x105, ESP_ERR_NOT_SUPPORTED = 0x106 };
typedef enum { ESP_OTA_IMG_NEW, ESP_OTA_IMG_PENDING_VERIFY, ESP_OTA_IMG_VALID,
    ESP_OTA_IMG_INVALID, ESP_OTA_IMG_ABORTED, ESP_OTA_IMG_UNDEFINED = -1 } esp_ota_img_states_t;
''' + source[start:end] + r'''
int main(void) {
    /* Factory images have no OTA state record. */
    assert(hs_audio_image_ready(ESP_ERR_NOT_FOUND, ESP_OTA_IMG_UNDEFINED));
    assert(hs_audio_image_ready(ESP_ERR_NOT_SUPPORTED, ESP_OTA_IMG_UNDEFINED));
    /* OTA slots stay gated until validated. */
    assert(hs_audio_image_ready(ESP_OK, ESP_OTA_IMG_VALID));
    assert(!hs_audio_image_ready(ESP_OK, ESP_OTA_IMG_NEW));
    assert(!hs_audio_image_ready(ESP_OK, ESP_OTA_IMG_PENDING_VERIFY));
    assert(!hs_audio_image_ready(ESP_OK, ESP_OTA_IMG_INVALID));
    assert(!hs_audio_image_ready(ESP_OK, ESP_OTA_IMG_ABORTED));
    assert(!hs_audio_image_ready(ESP_OK, ESP_OTA_IMG_UNDEFINED));
    /* Other query failures do not prove the image is safe. */
    assert(!hs_audio_image_ready(ESP_FAIL, ESP_OTA_IMG_VALID));
    assert(!hs_audio_image_ready(ESP_ERR_INVALID_ARG, ESP_OTA_IMG_VALID));
    return 0;
}
'''
with tempfile.TemporaryDirectory() as temp:
    c = Path(temp) / 'gate.c'
    exe = Path(temp) / ('gate.exe' if os.name == 'nt' else 'gate')
    c.write_text(code, encoding='utf-8')
    subprocess.run(['gcc', '-std=c11', '-Wall', '-Wextra', '-Werror', str(c), '-o', str(exe)], check=True)
    subprocess.run([str(exe)], check=True)
print('PASS deferred HS audio gate: factory baseline, validated OTA only')
