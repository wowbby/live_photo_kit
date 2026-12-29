package dev.livephoto.kit;

import java.io.*;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;

/** Host JVM tests: no Android API, network, private media, or mock parser. */
public final class MotionPhotoParserTest {
    private static int count;

    private static void badge(byte[] image, boolean expected) throws IOException {
        File file = File.createTempFile("album-badge", ".img");
        try {
            Files.write(file.toPath(), image);
            if (MotionPhotoParser.hasMotionBadge(file) != expected)
                throw new AssertionError("wrong motion badge for fixture");
            count++;
        } finally {
            Files.delete(file.toPath());
        }
    }

    public static void main(String[] args) throws Exception {
        byte[] movie = concat(box("ftyp", "isom0000".getBytes()), box("moov", new byte[8]), box("mdat", new byte[]{1,2,3}));
        check("legacy JPEG range", jpeg(xmp("C:MicroVideo='1' C:MicroVideoVersion='1' C:MicroVideoOffset='" + movie.length + "'", ""), movie), "candidate");
        check("modern directory", jpeg(modern(movie.length, 0, ""), movie), "candidate");
        standalone(jpeg(modern(movie.length,0,""),movie), "JPEG");
        standalone(jpeg(xmp("C:MicroVideo='1' C:MicroVideoOffset='"+movie.length+"'", ""),movie), "legacy");
        standalone(heif("heic",modern(movie.length,8,"").replace("image/jpeg","image/heic"),movie), "HEIC");
        standalone(heif("avif",modern(movie.length,8,"").replace("image/jpeg","image/avif"),movie), "AVIF");
        standalone(jpeg(xmp("C:MotionPhoto='0' C:MicroVideo='1' C:MicroVideoOffset='"+movie.length+"'", ""),movie),
                "disabled Motion Photo with retained MP4");
        badge(jpeg(modern(movie.length, 0, ""), movie), true);
        badge(heif("heic", modern(movie.length, 8, "").replace("image/jpeg","image/heic"), movie), true);
        badge(jpeg(xmp("C:MicroVideo='1' C:MicroVideoOffset='" + movie.length + "'", ""), movie), true);
        badge(jpeg(xmp("C:MotionPhoto='0' C:MicroVideo='1'", ""), movie), false);
        badge(jpeg("", new byte[0]), false);
        check("ordinary JPEG", jpeg("", new byte[0]), "still");
        String gainMap = "<rdf:Description xmlns:rdf='http://www.w3.org/1999/02/22-rdf-syntax-ns#' "
                + "xmlns:apdi='http://ns.apple.com/pixeldatainfo/1.0/' "
                + "apdi:AuxiliaryImageType='urn:com:apple:photo:2020:aux:hdrgainmap'/>";
        // Baseline SOF (4x4, one component) and a complete nested JPEG marker stream.
        byte[] frame = {(byte)0xff,(byte)0xc0,0,11,8,0,4,0,4,1,1,0x11,0};
        byte[] auxiliary=jpeg(gainMap,new byte[0]);
        byte[] hdr=jpeg("",concat(new byte[]{(byte)0xff,(byte)0xd8},frame,
                java.util.Arrays.copyOfRange(auxiliary,2,auxiliary.length)));
        byte[] gainMapJpeg = concat(new byte[]{(byte)0xff,(byte)0xd8},frame,
                java.util.Arrays.copyOfRange(auxiliary,2,auxiliary.length));
        String videoItem = "<G:Item I:Mime='video/mp4'";
        String gainItem = "<G:Item I:Mime='image/jpeg' I:Semantic='GainMap' I:Length='" + gainMapJpeg.length + "'/>";
        String xiaomi = modern(movie.length, 0, "").replace(videoItem,
                gainItem + "</rdf:li><rdf:li rdf:parseType='Resource'>" + videoItem + " I:Padding='0'");
        byte[] motionTail = concat(gainMapJpeg, movie);
        check("Xiaomi JPEG with zero video padding", jpeg(xiaomi, motionTail), "candidate");
        standalone(jpeg(xiaomi, motionTail), "Xiaomi HDR JPEG");
        for (String bad : new String[]{"1", "-1", "abc"}) {
            String invalid = xiaomi.replace(videoItem + " I:Padding='0'", videoItem + " I:Padding='" + bad + "'");
            check("invalid video padding " + bad, jpeg(invalid, motionTail), "incomplete");
        }
        check("zero padding on gain map", jpeg(xiaomi.replace("I:Semantic='GainMap'",
                "I:Semantic='GainMap' I:Padding='0'"), motionTail), "incomplete");
        check("zero video padding with missing gain map", jpeg(xiaomi, movie), "incomplete");
        byte[] disabledHdr = jpeg(xmp("C:MotionPhoto='0'", ""), gainMapJpeg);
        checkDisabledHdr(disabledHdr, movie);
        check("static JPEG with auxiliary HDR gain map", hdr, "still");
        check("gain map does not authorize other trailing bytes", concat(hdr, movie), "unsupported");
        check("non-gain-map secondary JPEG remains unclassified", jpeg("", jpeg("", new byte[0])), "unsupported");
        check("flag without video", jpeg(xmp("C:MotionPhoto='1'", ""), new byte[0]), "incomplete");
        check("offset outside file", jpeg(xmp("C:MicroVideo='1' C:MicroVideoOffset='999999'", ""), movie), "incomplete");
        check("length overflows long", jpeg(modern("9999999999999999999999", 0, ""), movie), "incomplete");
        check("truncated movie", jpeg(modern(movie.length, 0, ""), java.util.Arrays.copyOf(movie, movie.length-1)), "incomplete");
        check("flag zero defeats appended video", jpeg(xmp("C:MotionPhoto='0' C:MicroVideo='1' C:MicroVideoOffset='"+movie.length+"'", ""), movie), "still");
        check("namespace spoof", jpeg(xmp("C:MicroVideo='1' C:MicroVideoOffset='"+movie.length+"'", "").replace("http://ns.google.com/photos/1.0/camera/", "https://attacker.invalid/"), movie), "unsupported");
        check("modern ignores legacy offset", jpeg(modern(movie.length, 0, " C:MicroVideoOffset='999999'"), movie), "candidate");
        check("directory padding checked", jpeg(modern(movie.length, 4, ""), movie), "incomplete");
        check("valid directory padding", jpeg(modern(movie.length, 4, ""), concat(new byte[4], movie)), "candidate");
        check("unknown version", jpeg(modern(movie.length, 0, "").replace("MotionPhotoVersion='1'", "MotionPhotoVersion='99'"), movie), "unsupported");
        check("DOCTYPE rejected", jpeg("<!DOCTYPE x [<!ENTITY e SYSTEM 'file:///etc/passwd'>]>"+modern(movie.length, 0, ""), movie), "incomplete");
        check("truncated JPEG", new byte[]{(byte)255,(byte)216,(byte)255,(byte)225,0,10,1}, "incomplete");
        check("movie has no mdat", jpeg(xmp("C:MicroVideo='1' C:MicroVideoOffset='16'", ""), box("ftyp", "isom0000".getBytes())), "incomplete");
        check("HEIC mpvd explicit unsupported", concat(box("ftyp", "heic0000".getBytes()), box("mpvd", movie)), "unsupported");
        check("negative video length", jpeg(modern(-1, 0, ""), movie), "incomplete");
        check("zero video length", jpeg(modern(0, 0, ""), movie), "incomplete");
        check("conflicting XMP attributes", jpeg(modern(movie.length, 0, "").replace("</rdf:Description>", "<C:MotionPhoto>0</C:MotionPhoto></rdf:Description>"), movie), "incomplete");
        check("duplicate primary item", jpeg(modern(movie.length, 0, "").replace("I:Semantic='MotionPhoto'", "I:Semantic='Primary'"), movie), "incomplete");
        check("video must be final directory item", jpeg(modern(movie.length, 0, "").replace("</rdf:Seq>", "<rdf:li><G:Item I:Semantic='Other' I:Mime='application/octet-stream' I:Length='0'/></rdf:li></rdf:Seq>"), movie), "incomplete");
        check("unknown video MIME", jpeg(modern(movie.length, 0, "").replace("video/mp4", "video/webm"), movie), "unsupported");
        check("ordinary HEIC", heif("heic", "", null), "still");
        check("ordinary AVIF", heif("avif", "", null), "still");
        String heicXmp=modern(movie.length,8,"").replace("image/jpeg","image/heic");
        String avifXmp=heicXmp.replace("image/heic","image/avif");
        check("HEIC standard mpvd", heif("heic",heicXmp,movie), "candidate");
        check("HEIC still rejects secondary padding", heif("heic",
                heicXmp.replace(videoItem, videoItem + " I:Padding='0'"), movie), "incomplete");
        check("AVIF standard mpvd", heif("avif",avifXmp,movie), "candidate");
        check("HEIC missing mpvd", heif("heic",heicXmp,null), "incomplete");
        check("HEIC mpvd missing XMP", heif("heic","",movie), "unsupported");
        check("HEIC incorrect padding", heif("heic",heicXmp.replace("Padding='8'","Padding='0'"),movie), "incomplete");
        check("HEIC incorrect video length", heif("heic",heicXmp.replace("Length='43'","Length='42'"),movie), "incomplete");
        check("HEIC wrong primary MIME", heif("heic",avifXmp,movie), "incomplete");
        check("HEIC corrupt movie box", heif("heic",heicXmp,new byte[movie.length]), "incomplete");
        check("HEIC trailing box after mpvd", concat(heif("heic",heicXmp,movie),box("free",new byte[0])), "incomplete");
        check("HEIC unknown top level structure", concat(heif("heic","",null),box("uuid",new byte[16])), "unsupported");
        byte[] badLocation=heif("heic",heicXmp,movie);
        int iloc=indexOf(badLocation,"iloc");
        java.util.Arrays.fill(badLocation,iloc+32,iloc+36,(byte)255);
        check("HEIC XMP extent beyond container",badLocation,"incomplete");
        byte[] zeroMpvd=heif("heic",heicXmp,movie);
        int mpvd=indexOf(zeroMpvd,"mpvd");java.util.Arrays.fill(zeroMpvd,mpvd-4,mpvd,(byte)0);
        check("HEIC zero sized mpvd forbidden",zeroMpvd,"incomplete");
        byte[] truncated=heif("heic",heicXmp,movie);
        check("HEIC truncated mpvd",java.util.Arrays.copyOf(truncated,truncated.length-1),"incomplete");
        byte[] badReference=heif("heic",heicXmp,movie);
        int reference=indexOf(badReference,"iloc");badReference[reference+29]=1;
        check("HEIC external extent reference unsupported",badReference,"unsupported");
        byte[] wideOffset=heif("heic",heicXmp,movie);
        wideOffset[indexOf(wideOffset,"iloc")+8]=(byte)0xF4;
        check("HEIC unknown offset width unsupported",wideOffset,"unsupported");
        byte[] xmpInVideo=heif("heic",heicXmp,movie);
        int target=indexOf(xmpInVideo,"mpvd")+4;
        java.nio.ByteBuffer.wrap(xmpInVideo).putInt(indexOf(xmpInVideo,"iloc")+32,target);
        check("HEIC XMP must be in image data",xmpInVideo,"incomplete");
        check("HEIC multiple mpvd rejected",concat(heif("heic",heicXmp,movie),box("mpvd",movie)),"incomplete");
        check("AVIF sequence not downgraded",heif("avis","",null),"unsupported");
        check("HEIC legacy not guessed",heif("heic",xmp("C:MicroVideo='1' C:MicroVideoOffset='43'",""),movie),"unsupported");
        check("HEIC idat XMP construction",heifIdat(heicXmp,movie,false),"candidate");
        check("HEIC fragmented XMP extents",heifIdat(heicXmp,movie,true),"candidate");
        String extraItem=heicXmp.replace("I:Length='43'", "I:Length='42'");
        extraItem=extraItem.replace("<rdf:li rdf:parseType='Resource'><G:Item I:Mime='video/mp4'", "<rdf:li><G:Item I:Mime='application/octet-stream' I:Semantic='Other' I:Length='1'/></rdf:li><rdf:li rdf:parseType='Resource'><G:Item I:Mime='video/mp4'");
        check("HEIC mpvd may only contain video",heif("heic",extraItem,movie),"unsupported");
        byte[] idatFile=heifIdat(heicXmp,movie,false);
        byte[] brands=new byte[4104];System.arraycopy("heic".getBytes(),0,brands,0,4);
        check("HEIF ftyp brand table bounded",concat(box("ftyp",brands),java.util.Arrays.copyOfRange(idatFile,20,idatFile.length)),"unsupported");
        check("HEIF aggregate extents bounded",heifIdat(heicXmp,movie,false,4096),"unsupported");
        File heifRange=fixture(heif("heic",heicXmp,movie));
        try {
            MotionPhotoParser.Result range=MotionPhotoParser.inspect(heifRange);
            if(range.videoLength!=43||range.videoOffset!=heifRange.length()-43)throw new AssertionError("HEIC exact payload range");
        } finally {heifRange.delete();}
        File file=fixture(jpeg(modern(movie.length,0,""),movie));
        try {
            MotionPhotoParser.Result result=MotionPhotoParser.inspect(file);
            if (result.videoLength != 43 || result.videoOffset != file.length()-43) throw new AssertionError("range not exact");
        } finally {file.delete();}
        System.out.println("PASS: "+count+" parser cases + exact byte-range assertion. Candidate is structural only; no playback claim.");
    }
    private static void check(String label, byte[] content, String want) throws Exception {
        File file=fixture(content);
        try {
            MotionPhotoParser.Result actual=MotionPhotoParser.inspect(file);
            if(!want.equals(actual.status)) throw new AssertionError(label+": expected "+want+", got "+actual.status+" ("+actual.reason+")");
            count++;
        } finally {file.delete();}
    }
    private static File fixture(byte[] b) throws IOException {File f=File.createTempFile("motion-test-", ".jpg"); Files.write(f.toPath(),b);return f;}
    private static String modern(Object length,int padding,String extra) {
        return xmp("C:MotionPhoto='1' C:MotionPhotoVersion='1'"+extra,
            "<G:Directory><rdf:Seq><rdf:li rdf:parseType='Resource'><G:Item I:Mime='image/jpeg' I:Semantic='Primary' I:Padding='"+padding+"'/></rdf:li>"+
            "<rdf:li rdf:parseType='Resource'><G:Item I:Mime='video/mp4' I:Semantic='MotionPhoto' I:Length='"+length+"'/></rdf:li></rdf:Seq></G:Directory>");
    }
    private static String xmp(String attrs,String children) {
        return "<x:xmpmeta xmlns:x='adobe:ns:meta/'><rdf:RDF xmlns:rdf='http://www.w3.org/1999/02/22-rdf-syntax-ns#'><rdf:Description xmlns:C='http://ns.google.com/photos/1.0/camera/' xmlns:G='http://ns.google.com/photos/1.0/container/' xmlns:I='http://ns.google.com/photos/1.0/container/item/' "+attrs+">"+children+"</rdf:Description></rdf:RDF></x:xmpmeta>";
    }
    private static int indexOf(byte[] bytes,String type) {
        byte[] needle=type.getBytes(StandardCharsets.US_ASCII);
        for(int i=0;i<=bytes.length-needle.length;i++){
            boolean found=true;for(int j=0;j<needle.length;j++)if(bytes[i+j]!=needle[j])found=false;
            if(found)return i;
        }throw new AssertionError("missing box "+type);
    }
    // ISO BMFF full boxes, item-info version 2 and file-offset iloc version 0.
    // Image bytes are deliberately synthetic: this suite validates the parser, not decoding.
    private static byte[] heif(String brand,String xml,byte[] movie)throws IOException {
        byte[] xmpBytes=xml.getBytes(StandardCharsets.UTF_8);
        byte[] ftyp=box("ftyp",concat(brand.getBytes(StandardCharsets.US_ASCII),new byte[4],"mif1".getBytes()));
        byte[] imageInfo=box("infe",concat(new byte[]{2,0,0,0,0,1,0,0},(brand.equals("avif")?"av01":"hvc1").getBytes(),new byte[]{0}));
        byte[] xmpInfo=box("infe",concat(new byte[]{2,0,0,0,0,2,0,0},"mime".getBytes(),new byte[]{0},"application/rdf+xml".getBytes(),new byte[]{0}));
        byte[] iinf=box("iinf",concat(new byte[]{0,0,0,0,0,(byte)(xml.isEmpty()?1:2)},imageInfo,xml.isEmpty()?new byte[0]:xmpInfo));
        byte[] pitm=box("pitm",new byte[]{0,0,0,0,0,1});
        int ilocLength=xml.isEmpty()?30:44;
        int dataOffset=ftyp.length+12+pitm.length+iinf.length+ilocLength+8;
        ByteArrayOutputStream bytes=new ByteArrayOutputStream();DataOutputStream loc=new DataOutputStream(bytes);
        loc.writeInt(0);loc.writeByte(0x44);loc.writeByte(0);loc.writeShort(xml.isEmpty()?1:2);
        loc.writeShort(1);loc.writeShort(0);loc.writeShort(1);loc.writeInt(dataOffset);loc.writeInt(4);
        if(!xml.isEmpty()){loc.writeShort(2);loc.writeShort(0);loc.writeShort(1);loc.writeInt(dataOffset+4);loc.writeInt(xmpBytes.length);}
        byte[] meta=box("meta",concat(new byte[4],pitm,iinf,box("iloc",bytes.toByteArray())));
        return concat(ftyp,meta,box("mdat",concat(new byte[4],xmpBytes)),movie==null?new byte[0]:box("mpvd",movie));
    }
    private static byte[] heifIdat(String xml,byte[] movie,boolean split)throws IOException {
        return heifIdat(xml,movie,split,1);
    }
    private static byte[] heifIdat(String xml,byte[] movie,boolean split,int imageExtents)throws IOException {
        byte[] source=heif("heic",xml,movie);
        int infoStart=indexOf(source,"iinf")-4;
        int infoLength=java.nio.ByteBuffer.wrap(source).getInt(infoStart);
        byte[] iinf=java.util.Arrays.copyOfRange(source,infoStart,infoStart+infoLength);
        byte[] text=xml.getBytes(StandardCharsets.UTF_8);
        ByteArrayOutputStream bytes=new ByteArrayOutputStream();DataOutputStream loc=new DataOutputStream(bytes);
        loc.writeInt(0x01000000);loc.writeByte(0x44);loc.writeByte(0);loc.writeShort(2);
        loc.writeShort(1);loc.writeShort(1);loc.writeShort(0);loc.writeShort(imageExtents);
        for(int i=0;i<imageExtents;i++){loc.writeInt(0);loc.writeInt(4);}
        loc.writeShort(2);loc.writeShort(1);loc.writeShort(0);loc.writeShort(split?2:1);
        loc.writeInt(4);loc.writeInt(split?20:text.length);
        if(split){loc.writeInt(24);loc.writeInt(text.length-20);}
        byte[] meta=box("meta",concat(new byte[4],box("pitm",new byte[]{0,0,0,0,0,1}),iinf,box("iloc",bytes.toByteArray()),box("idat",concat(new byte[4],text))));
        return concat(box("ftyp",concat("heic".getBytes(),new byte[4],"mif1".getBytes())),meta,box("mpvd",movie));
    }
    private static byte[] jpeg(String xml,byte[] tail) throws IOException {
        ByteArrayOutputStream bytes=new ByteArrayOutputStream(); DataOutputStream out=new DataOutputStream(bytes);
        out.writeShort(0xffd8);
        if (!xml.isEmpty()) {byte[] payload=("http://ns.adobe.com/xap/1.0/\0"+xml).getBytes(StandardCharsets.UTF_8);out.writeShort(0xffe1);out.writeShort(payload.length+2);out.write(payload);}
        out.writeShort(0xffda);out.writeShort(2);out.write(new byte[]{1,2,(byte)255,0,3,(byte)255,(byte)217});out.write(tail);return bytes.toByteArray();
    }
    private static void checkDisabledHdr(byte[] hdr, byte[] movie) throws Exception {
        File source = File.createTempFile("motion-hdr-", ".jpg"), output = File.createTempFile("hdr-still-", ".jpg");
        try {
            Files.write(source.toPath(),hdr);
            MotionPhotoParser.Result parsed = MotionPhotoParser.inspect(source);
            if (!"still".equals(parsed.status) || parsed.disabledMotionTail)
                throw new AssertionError("HDR-only MotionPhoto=0 must retain gain map");
            Files.write(source.toPath(),concat(hdr,movie));
            MotionPhotoParser.extractStill(source,output,MotionPhotoParser.inspect(source));
            if (!java.util.Arrays.equals(hdr,Files.readAllBytes(output.toPath())))
                throw new AssertionError("MotionPhoto=0 must retain complete HDR image and omit trailing movie");
            count+=2;
        } finally {source.delete();output.delete();}
    }
    private static void standalone(byte[] bytes,String label)throws Exception {
        File source=File.createTempFile("motion-source-",".bin"), output=File.createTempFile("motion-image-",".bin");
        try {
            Files.write(source.toPath(),bytes);
            MotionPhotoParser.Result parsed=MotionPhotoParser.inspect(source);
            MotionPhotoParser.extractStill(source,output,parsed);
            if(output.length()>=source.length()-parsed.videoLength+1)throw new AssertionError(label+" video leaked");
            if(!"still".equals(MotionPhotoParser.inspect(output).status))throw new AssertionError(label+" stale motion declaration");
            if(!java.util.Arrays.equals(bytes,Files.readAllBytes(source.toPath())))throw new AssertionError("source changed");
            count++;
        } finally {source.delete();output.delete();}
    }
    private static byte[] box(String type,byte[] data) throws IOException {ByteArrayOutputStream b=new ByteArrayOutputStream();DataOutputStream out=new DataOutputStream(b);out.writeInt(data.length+8);out.write(type.getBytes(StandardCharsets.US_ASCII));out.write(data);return b.toByteArray();}
    private static byte[] concat(byte[]... arrays) throws IOException {ByteArrayOutputStream b=new ByteArrayOutputStream();for(byte[] a:arrays)b.write(a);return b.toByteArray();}
}
