package dev.livephoto.kit;

import java.io.File;
import java.nio.file.Files;
import java.util.*;

/** Exercises real cache retirement and late player callbacks, without claiming device playback. */
public final class InlinePlaybackStateTest {
    private static int count;
    public static void main(String[] args) throws Exception {
        File root=Files.createTempDirectory("inline-state-").toFile();
        try {
            ResourceCache cache=new ResourceCache(root,2,100);
            File dir=cache.createDirectory(), still=new File(dir,"still.jpg"), video=new File(dir,"clip.mp4");
            Files.write(still.toPath(),new byte[]{1}); Files.write(video.toPath(),new byte[]{2});
            Map<String,Object> entry=new HashMap<>();
            entry.put("stillPath",still.getPath());entry.put("videoPath",video.getPath());
            entry.put("canPreview",true);entry.put("format","motionPhoto");entry.put("status","verified");
            entry.put("resources",Arrays.asList(resource(still),resource(video)));
            cache.put("asset","v1",dir,entry);
            InlinePlaybackState state=new InlinePlaybackState(cache,"asset",still.getPath(),video.getPath(),"motionPhoto");
            List<Boolean> replies=new ArrayList<>(); List<String> errors=new ArrayList<>();
            InlinePlaybackState.Reply reply=(played,error)->{replies.add(played);errors.add(error);};
            long first=state.begin(reply);
            require(first>0,"first play starts");
            require(state.begin(reply)==0,"concurrent play rejected without replacing first reply");
            state.stop();
            require(replies.equals(Arrays.asList(false)),"stop before rendering reports false");
            state.rendered(first);state.complete(first,null);
            require(replies.size()==1,"late rendering and completion ignored after stop");
            long second=state.begin(reply);
            state.rendered(first);state.complete(second,null);
            require(replies.equals(Arrays.asList(false,false)),"prior rendering cannot mark a replay successful");
            state.stop();
            long third=state.begin(reply);state.rendered(third);state.stop();
            require(replies.equals(Arrays.asList(false,false,true)),"stop after real render reports played");
            long fourth=state.begin(reply);state.complete(fourth,"decode failure");
            require(errors.get(3).equals("decode failure"),"decoder error delivered once");
            state.complete(fourth,"late error");require(replies.size()==4,"duplicate terminal event ignored");
            long fifth=state.begin(reply);cache.invalidate("asset");
            require(video.exists(),"playing snapshot survives refresh");
            state.close();require(!dir.exists(),"detach closes pending play and releases retired cache");
            state.rendered(fifth);state.stop();state.close();
            require(replies.size()==5&&!replies.get(4),"dispose is idempotent and does not claim rendering");
            require(state.begin(reply)==-2,"disposed view rejects future plays");
            InlinePlaybackState stale=new InlinePlaybackState(cache,"asset",still.getPath(),video.getPath(),"motionPhoto");
            require(stale.begin(reply)==-1,"stale snapshot fails before accepting player work");

            File heldDir=cache.createDirectory(), heldStill=new File(heldDir,"still.jpg"), heldVideo=new File(heldDir,"clip.mp4");
            Files.write(heldStill.toPath(),new byte[]{1}); Files.write(heldVideo.toPath(),new byte[]{2});
            Map<String,Object> heldEntry=new HashMap<>(entry);
            heldEntry.put("stillPath",heldStill.getPath());heldEntry.put("videoPath",heldVideo.getPath());
            heldEntry.put("resources",Arrays.asList(resource(heldStill),resource(heldVideo)));
            cache.put("held","v1",heldDir,heldEntry);
            InlinePlaybackState held=new InlinePlaybackState(cache,"held",heldStill.getPath(),heldVideo.getPath(),"motionPhoto");
            List<Boolean> heldReplies=new ArrayList<>();
            long ended=held.begin((played,error)->heldReplies.add(played));
            require(held.rendered(ended),"first rendered frame signals cover readiness");
            require(!held.rendered(ended),"duplicate rendering event cannot signal cover readiness twice");
            cache.invalidate("held");held.complete(ended,null);
            require(heldReplies.equals(Arrays.asList(true)),"normal completion replies before cover handoff");
            require(heldVideo.exists(),"completed player keeps its cache until Flutter restores cover and stops it");
            require(held.begin(reply)==0,"retained completed player cannot be replaced before stop");
            held.complete(ended,null);
            require(!held.rendered(ended),"completed generation cannot hide the restored cover");
            require(heldReplies.size()==1,"late completion cannot finish the cover handoff twice");
            held.stop();require(!heldDir.exists(),"cover handoff stop releases completed snapshot");
            held.close();
            System.out.println("PASS: "+count+" inline playback state and lease checks.");
        } finally {remove(root);}
    }
    private static Map<String,Object> resource(File file) {Map<String,Object> r=new HashMap<>();r.put("path",file.getPath());r.put("bytes",1);return r;}
    private static void require(boolean ok,String label){if(!ok)throw new AssertionError(label);count++;}
    private static void remove(File f){File[] children=f.listFiles();if(children!=null)for(File c:children)remove(c);f.delete();}
}
