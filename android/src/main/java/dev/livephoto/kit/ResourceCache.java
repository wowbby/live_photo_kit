package dev.livephoto.kit;

import java.io.*;
import java.util.*;

/** Owns cache directories for the process. Active native previews and exports may delay eviction. */
public final class ResourceCache {
    static final long PROCESS_MAX_BYTES = 2L * 1024 * 1024 * 1024;
    private static ResourceCache process;
    public static synchronized ResourceCache forProcess(File root) throws IOException {
        if(process==null) process=new ResourceCache(root,32,PROCESS_MAX_BYTES);
        return process;
    }
    private final File root;
    private final int maxEntries;
    private final long maxBytes;
    private final LinkedHashMap<String,Entry> entries=new LinkedHashMap<>(16,0.75f,true);
    private final Map<String,File> leases=new HashMap<>();
    private final Map<File,Long> retired=new HashMap<>();
    private final Map<File,Entry> retainedVersions=new HashMap<>();
    private static final class Entry {
        final String id, key; final File directory; final Map<String,?> value; final long bytes;
        Entry(String id,String key,File dir,Map<String,?> value){this.id=id;this.key=key;directory=dir;this.value=value;bytes=size(dir);}
    }
    ResourceCache(File root,int maxEntries,long maxBytes)throws IOException {
        this.root=root.getCanonicalFile();this.maxEntries=maxEntries;this.maxBytes=maxBytes;
        if(!root.isDirectory()&&!root.mkdirs())throw new IOException("无法创建媒体缓存根目录");
    }
    public synchronized File createDirectory() throws IOException {
        File directory=new File(root,UUID.randomUUID().toString());
        if(!directory.mkdir())throw new IOException("无法创建媒体缓存");
        return directory;
    }
    public static String albumVersion(String id,long size,long modified,long generation) {
        return size>0 && modified>0?id+":"+size+":"+modified+":"+generation:null;
    }
    public synchronized Map<String,?> get(String id,String key,boolean refresh) {
        Entry entry=entries.get(id);
        if(entry==null)return null;
        if(!refresh&&key!=null&&key.equals(entry.key)&&!"incomplete".equals(entry.value.get("status"))&&CachedResources.isIntact(entry.value))return entry.value;
        entries.remove(id);retireVersion(entry);return null;
    }
    public synchronized void invalidate(String id) {
        Iterator<Entry> oldVersions=retainedVersions.values().iterator();
        while(oldVersions.hasNext())if(oldVersions.next().id.equals(id))oldVersions.remove();
        Entry old=entries.remove(id);if(old!=null)retire(old.directory);
    }
    public static final class CapacityException extends IOException {
        CapacityException(){super("媒体缓存空间不足，请先释放已有照片结果后重试");}
    }
    public synchronized void put(String id,String key,File directory,Map<String,?> value) throws CapacityException {
        Entry old=entries.put(id,new Entry(id,key,directory,value));
        if(old!=null&&!old.directory.equals(directory))retireVersion(old);
        trim();
        if(!entries.containsKey(id))throw new CapacityException();
    }
    public synchronized void discard(File directory){retire(directory);}
    public synchronized boolean atLeaseLimit() { return leases.size()>=32; }
    public synchronized String pinPreview(String id,String path) {
        Entry entry=entries.get(id);
        if(entry==null||!Boolean.TRUE.equals(entry.value.get("canPreview"))||!Objects.equals(path,entry.value.get("videoPath"))||!CachedResources.isIntact(entry.value))return null;
        if(atLeaseLimit())return null;
        String lease=UUID.randomUUID().toString();leases.put(lease,entry.directory);return lease;
    }
    public synchronized boolean hasPreviewLease(String lease,String path) {
        File directory=leases.get(lease);
        return directory!=null&&path!=null&&directory.equals(new File(path).getParentFile());
    }
    private Entry snapshot(String id,String stillPath,String videoPath) {
        if(stillPath==null)return null;
        Entry entry=entries.get(id);
        if(entry==null || !stillPath.equals(entry.value.get("stillPath"))) {
            entry=retainedVersions.get(new File(stillPath).getParentFile());
        }
        if(entry==null || !entry.id.equals(id) || !stillPath.equals(entry.value.get("stillPath"))
                || !Objects.equals(videoPath,entry.value.get("videoPath")))return null;
        return CachedResources.isIntact(entry.value)?entry:null;
    }
    public synchronized String retainResources(String id,String stillPath,String videoPath) {
        return retain(snapshot(id,stillPath,videoPath));
    }
    private String retain(Entry entry) {
        if(entry==null)return null;
        if(atLeaseLimit())return null;
        String lease=UUID.randomUUID().toString();leases.put(lease,entry.directory);return lease;
    }
    /** Inline playback must match the complete inspected snapshot, including its format. */
    public synchronized String retainInlinePreview(String id,String stillPath,String videoPath,String format) {
        Entry entry=snapshot(id,stillPath,videoPath);
        if(entry==null||videoPath==null||!Boolean.TRUE.equals(entry.value.get("canPreview"))||
                (!"motionPhoto".equals(format)&&!"portableMotion".equals(format))||!Objects.equals(format,entry.value.get("format")))return null;
        return retain(entry);
    }
    public synchronized void releasePreview(String lease) {
        File directory=leases.remove(lease);
        if(directory!=null&&retired.containsKey(directory)&&!leases.containsValue(directory)){
            retired.remove(directory);retainedVersions.remove(directory);delete(directory);
        }
    }
    private void trim() {
        long bytes=0;for(Entry e:entries.values())bytes+=e.bytes;
        for(long retainedBytes:retired.values())bytes+=retainedBytes;
        Iterator<Entry> oldest=entries.values().iterator();
        while(entries.size()>maxEntries||bytes>maxBytes){
            if(!oldest.hasNext())break;
            Entry e=oldest.next();
            if(leases.containsValue(e.directory))continue;
            oldest.remove();bytes-=e.bytes;retireVersion(e);
        }
    }
    private void retireVersion(Entry entry) {
        if(leases.containsValue(entry.directory))retainedVersions.put(entry.directory,entry);
        retire(entry.directory);
    }
    private void retire(File directory) {
        if(leases.containsValue(directory))retired.put(directory,size(directory));else delete(directory);
    }
    private static long size(File file){File[] children=file.listFiles();if(children==null)return file.length();long n=0;for(File child:children)n+=size(child);return n;}
    private static void delete(File file){File[] children=file.listFiles();if(children!=null)for(File child:children)delete(child);if(file.exists()&&!file.delete())file.deleteOnExit();}
}
