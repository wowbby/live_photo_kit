package dev.livephoto.kit;

import java.io.File;

/** Independent delivery preparation cannot invalidate the already verified original/video. */
final class StandaloneStill {
    interface Preparation { void extractAndValidate(File destination) throws Exception; }
    final File file;
    final boolean deliveryReady;
    final String warning;
    private StandaloneStill(File file, boolean deliveryReady, String warning) {
        this.file = file; this.deliveryReady = deliveryReady; this.warning = warning;
    }
    static StandaloneStill prepare(File original, File destination, Preparation preparation) {
        try {
            preparation.extractAndValidate(destination);
            return new StandaloneStill(destination, true, null);
        } catch (Exception error) {
            destination.delete();
            return new StandaloneStill(original, false,
                "独立图片提取失败，保留原始动态容器与已验证视频；暂不可交付独立双资源：" + error.getMessage());
        }
    }
}
