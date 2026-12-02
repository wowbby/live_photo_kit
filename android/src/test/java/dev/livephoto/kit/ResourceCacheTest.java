package dev.livephoto.kit;
import java.io.*;
import java.nio.file.Files;
import java.util.*;

/** Real temporary files exercise eviction, retry and preview leases. */
public final class ResourceCacheTest {
    private static int count;
    public static void main(String[] args) throws Exception {
        File root=Files.createTempDirectory("resource-cache-test-").toFile();
        try {
            File history=new File(root,"previous-process");history.mkdir();
            Files.write(new File(history,"partial").toPath(),new byte[]{1});
            ResourceCache cache=new ResourceCache(root,2,100);
            require(history.exists(),"cache does not erase unowned siblings");
            require(ResourceCache.albumVersion("1",0,11,-1)==null && ResourceCache.albumVersion("1",10,0,-1)==null,"unknown size or modification cannot be reused");
            require(!ResourceCache.albumVersion("1",10,11,12).equals(ResourceCache.albumVersion("1",10,11,13)),"different MediaStore generations separate same-second equal-sized writes");
            require(ResourceCache.albumVersion("1",10,11,-1)!=null,"older MediaStore can use positive modification and size");
            put(cache,"unknown",null,"still",2);
            require(cache.get("unknown",null,false)==null,"missing album version always rereads bytes");
            File a=put(cache,"a","a:1","still",3), b=put(cache,"b","b:1","still",3);
            require(cache.get("a","a:1",false)!=null,"intact cache reused");
            File c=put(cache,"c","c:1","still",3);
            require(a.exists()&&!b.exists()&&c.exists(),"least recently used directory physically evicted");
            require(cache.get("a","a:1",true)==null&&!a.exists(),"refresh bypasses and reclaims same metadata");
            File retry=put(cache,"retry","retry:1","incomplete",3);
            require(retry.exists(),"incomplete cover remains available for editing");
            require(cache.get("retry","retry:1",false)==null&&!retry.exists(),"incomplete retry reclaims prior directory");
            File stale=put(cache,"stale","stale:1","still",3);
            require(cache.get("stale","stale:2",false)==null&&!stale.exists(),"metadata replacement reclaimed");
            File damaged=put(cache,"damage","damage:1","still",3);
            new File(damaged,"original").delete();
            require(cache.get("damage","damage:1",false)==null&&!damaged.exists(),"invalid cache reclaimed");
            File pinned=put(cache,"p","p:1","verified",3);
            String path=new File(pinned,"original").getPath();
            require(cache.retainInlinePreview("p", "/stale", path, "motionPhoto") == null, "inline preview rejects mismatched still");
            require(cache.retainInlinePreview("p", path, "/unmanaged", "motionPhoto") == null, "inline preview rejects arbitrary video");
            require(cache.retainInlinePreview("p", path, path, "still") == null, "inline preview rejects wrong format");
            String inlineLease=cache.retainInlinePreview("p",path,path,"motionPhoto");
            require(inlineLease!=null,"inline preview retains exact pair");
            cache.releasePreview(inlineLease);
            String lease=cache.pinPreview("p",path);
            require(lease!=null,"verified preview pinned");
            require(cache.hasPreviewLease(lease,path),"preview owner can validate active lease");
            require(!cache.hasPreviewLease("old-process",path),"prior process lease rejected");
            require(cache.get("p","p:1",true)==null&&pinned.exists(),"refresh protects playing directory");
            put(cache,"p","p:1","verified",3);
            String oldSnapshot = cache.retainResources("p",path,path);
            String oldInline = cache.retainInlinePreview("p",path,path,"motionPhoto");
            require(oldSnapshot != null && oldInline != null,"retained historical pair remains usable after refresh");
            require(cache.retainResources("wrong",path,path) == null,"retained snapshot still checks asset id");
            require(cache.retainInlinePreview("p",path,path,"portableMotion")==null,"retained snapshot still checks format");
            cache.releasePreview(oldSnapshot);
            cache.releasePreview(oldInline);
            cache.releasePreview(lease);
            require(cache.retainResources("p",path,path)==null,"released old paths cannot be retained again");
            require(!pinned.exists(),"retired preview reclaimed when playback closes");
            require(cache.pinPreview("p","/unmanaged") == null,"unrecognized preview denied");
            File exporting=put(cache,"export","export:1","still",3);
            String exportPath=new File(exporting,"original").getPath();
            String exportLease=cache.retainResources("export",exportPath,null);
            require(exportLease!=null,"matching original retained for export");
            require(cache.retainResources("export","/stale",null)==null,"stale export snapshot rejected");
            cache.invalidate("export");
            require(exporting.exists(),"invalidation protects active export");
            cache.releasePreview(exportLease);
            require(!exporting.exists(),"export release reclaims retired source");
            File held=put(cache,"held","held:1","still",3);
            List<String> tokens=new ArrayList<>();
            for(int i=0;i<64;i++) {
                String token=cache.retainResources("held",new File(held,"original").getPath(),null);
                if(token==null)break;tokens.add(token);
            }
            require(!tokens.isEmpty()&&tokens.size()<64,"lease registry has a finite bound");
            cache.invalidate("held");
            for(String token:tokens){cache.releasePreview(token);cache.releasePreview(token);}
            require(!held.exists(),"all holders release and duplicate release is safe");
            ResourceCache process=ResourceCache.forProcess(new File(root,"process"));
            File surviving=put(process,"survive","survive:1","still",3);
            require(ResourceCache.forProcess(new File(root,"process"))==process&&surviving.exists(),"Activity recreation preserves process cache");
            File pending=cache.createDirectory(); Files.write(new File(pending,"partial").toPath(),new byte[]{1});
            cache.discard(pending);
            require(!pending.exists(),"failed read discarded");
            ResourceCache bytes=new ResourceCache(new File(root,"bytes"),32,10);
            File first=put(bytes,"1","1","still",6);File second=put(bytes,"2","2","still",6);
            require(!first.exists()&&second.exists(),"byte budget evicts old directory");
            String secondPath=new File(second,"original").getPath();
            String hold=bytes.retainResources("2",secondPath,null);
            bytes.get("2","2",true);
            try {
                put(bytes,"3","3","still",6);
                throw new AssertionError("published over-budget snapshot while historical lease held");
            } catch (IOException expected) {
                require(second.exists() && bytes.get("3","3",false)==null,"capacity rejection keeps retained version and clears new entry");
            }
            bytes.releasePreview(hold);
            require(put(bytes,"3","3","still",6).exists(),"space reclaimed after last historical lease release");
            System.out.println("PASS: "+count+" cache ownership and physical cleanup cases.");
        } finally { remove(root); }
    }
    private static File put(ResourceCache c,String id,String key,String status,int size)throws Exception {
        File dir=c.createDirectory(), file=new File(dir,"original");Files.write(file.toPath(),new byte[size]);
        Map<String,Object> r=new HashMap<>();r.put("path",file.getPath());r.put("bytes",size);
        Map<String,Object> value=new HashMap<>();value.put("stillPath",file.getPath());value.put("assetId",id);value.put("status",status);value.put("resources",Arrays.asList(r));
        if(status.equals("verified")){value.put("format","motionPhoto");value.put("canPreview",true);value.put("videoPath",file.getPath());}
        c.put(id,key,dir,value);return dir;
    }
    private static void require(boolean ok,String label){if(!ok)throw new AssertionError(label);count++;}
    private static void remove(File f){File[] children=f.listFiles();if(children!=null)for(File c:children)remove(c);f.delete();}
}
