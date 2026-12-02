package dev.livephoto.kit;

/** Main-thread ownership of one play and its exact cache snapshot. */
public final class InlinePlaybackState {
    public interface Reply { void complete(boolean played, String error); }
    public interface Source { Runnable acquire(); }
    private final Source source;
    private Reply pending;
    private Runnable lease;
    private long generation;
    private boolean played, closed;

    public InlinePlaybackState(ResourceCache cache,String assetId,String stillPath,String videoPath,String format) {
        this(() -> {
            String token = cache.retainInlinePreview(assetId, stillPath, videoPath, format);
            return token == null ? null : () -> cache.releasePreview(token);
        });
    }

    public InlinePlaybackState(Source source) {
        this.source = source;
    }
    /** Positive generation; 0 busy, -1 unavailable snapshot, -2 disposed. */
    public long begin(Reply reply) {
        if(closed)return -2;
        if(pending!=null||lease!=null)return 0;
        lease=source.acquire();
        if(lease==null)return -1;
        played=false;pending=reply;return ++generation;
    }
    public boolean isActive(long token) {return pending!=null&&token==generation;}
    /** True once, only for this request's first rendered frame. */
    public boolean rendered(long token) {
        if(!isActive(token)||played)return false;
        played=true;return true;
    }
    /** Successful playback holds its final frame and lease until Flutter restores its cover. */
    public void complete(long token,String error) {
        if(!isActive(token))return;
        Reply reply=pending;pending=null;
        if(error!=null)release();
        reply.complete(played,error);
    }
    private void release() {
        Runnable held = lease;
        lease = null;
        if (held != null) held.run();
    }
    /** The native caller releases the player before releasing this snapshot. */
    public void stop() {complete(generation,null);release();}
    public void close() {closed=true;stop();}
}
