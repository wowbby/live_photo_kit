package dev.livephoto.kit;
import java.io.*;
import java.nio.file.Files;
import java.util.*;

public final class CachedResourcesTest {
    public static void main(String[] args) throws Exception {
        File dir=Files.createTempDirectory("cache-test-").toFile();
        File still=new File(dir,"original.jpg"), video=new File(dir,"preview.mp4");
        try {
            Files.write(still.toPath(),new byte[]{1,2,3});
            Files.write(video.toPath(),new byte[]{4,5,6,7});
            Map<String,Object> asset=new HashMap<>();
            asset.put("status","verified");asset.put("videoPath",video.getPath());
            asset.put("resources",Arrays.asList(record(still,3),record(video,4)));
            if(!CachedResources.isIntact(asset))throw new AssertionError("intact cache rejected");
            Files.write(video.toPath(),new byte[]{4});
            if(CachedResources.isIntact(asset))throw new AssertionError("truncated preview reused as verified");
            Files.write(video.toPath(),new byte[]{4,5,6,7});
            video.delete();
            if(CachedResources.isIntact(asset))throw new AssertionError("deleted preview reused as verified");
            Files.write(video.toPath(),new byte[]{4,5,6,7});
            still.delete();
            if(CachedResources.isIntact(asset))throw new AssertionError("deleted original reused as verified");
            System.out.println("PASS: 4 cache resource integrity cases.");
        } finally {still.delete();video.delete();dir.delete();}
    }
    private static Map<String,Object> record(File file,long bytes) {Map<String,Object> r=new HashMap<>();r.put("path",file.getPath());r.put("bytes",bytes);return r;}
}
