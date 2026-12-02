package dev.livephoto.kit;
import java.io.File;
import java.util.List;
import java.util.Map;

/** Cache state can be reused only while every returned resource is still intact. */
public final class CachedResources {
    public static boolean isIntact(Map<String, ?> asset) {
        Object raw=asset.get("resources");
        if(!(raw instanceof List) || ((List<?>)raw).isEmpty())return false;
        String video=asset.get("videoPath") instanceof String ? (String)asset.get("videoPath") : null;
        boolean videoFound=false;
        for(Object entry:(List<?>)raw) {
            if(!(entry instanceof Map))return false;
            Map<?,?> r=(Map<?,?>)entry;
            if(!(r.get("path") instanceof String) || !(r.get("bytes") instanceof Number))return false;
            String path=(String)r.get("path");long size=((Number)r.get("bytes")).longValue();
            File file=new File(path);
            if(size<=0 || !file.isFile() || file.length()!=size)return false;
            if(path.equals(video))videoFound=true;
        }
        return !"verified".equals(asset.get("status")) || videoFound;
    }
}
