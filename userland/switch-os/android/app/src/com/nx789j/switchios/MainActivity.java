package com.nx789j.switchios;

import android.app.Activity;
import android.app.AlertDialog;
import android.os.Bundle;
import android.widget.Toast;

import java.io.BufferedReader;
import java.io.InputStreamReader;

public class MainActivity extends Activity {
    private boolean switching = false;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        getWindow().setBackgroundDrawableResource(android.R.color.transparent);
        showConfirmDialog();
    }

    private void showConfirmDialog() {
        new AlertDialog.Builder(this, android.R.style.Theme_DeviceDefault_Dialog_Alert)
            .setTitle("切换到 iOS 26.6.2")
            .setMessage("手机将立即重启并跳过菜单直接进入 iOS 系统。\n\n（如需回到安卓，在 iOS 中点「切回安卓」或直接重启即可）")
            .setPositiveButton("立即切换", (d, w) -> triggerSwitch())
            .setNegativeButton("取消", (d, w) -> finish())
            .setOnCancelListener(d -> finish())
            .show();
    }

    private void triggerSwitch() {
        if (switching) return;
        switching = true;
        Toast.makeText(this, "正在切换到 iOS 26.6.2…", Toast.LENGTH_SHORT).show();
        new Thread(() -> {
            try {
                Process p = new ProcessBuilder("su", "-c", "/data/adb/nx_switch_ios.sh")
                    .redirectErrorStream(true)
                    .start();
                StringBuilder out = new StringBuilder();
                try (BufferedReader br = new BufferedReader(new InputStreamReader(p.getInputStream()))) {
                    String line;
                    while ((line = br.readLine()) != null) {
                        out.append(line).append('\n');
                    }
                }
                int code = p.waitFor();
                if (code != 0) {
                    final String msg = out.toString().trim();
                    runOnUiThread(() -> showErrorDialog(code, msg));
                }
            } catch (final Exception e) {
                runOnUiThread(() -> showErrorDialog(-1, e.getMessage()));
            }
        }).start();
    }

    private void showErrorDialog(int code, String detail) {
        switching = false;
        String text = "执行切换失败（code=" + code + "）。\n\n"
            + "请先打开「KernelSU」→「超级用户」→ 找到「切换到 iOS」并开启 Root 权限，再重试。";
        if (detail != null && !detail.isEmpty()) {
            text += "\n\n详情：" + detail;
        }
        new AlertDialog.Builder(this, android.R.style.Theme_DeviceDefault_Dialog_Alert)
            .setTitle("需要 Root 权限")
            .setMessage(text)
            .setPositiveButton("知道了", (d, w) -> finish())
            .setOnCancelListener(d -> finish())
            .show();
    }
}
