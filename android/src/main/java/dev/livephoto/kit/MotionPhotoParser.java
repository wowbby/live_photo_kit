package dev.livephoto.kit;

import java.io.*;
import java.nio.charset.StandardCharsets;
import java.util.*;
import javax.xml.parsers.DocumentBuilderFactory;
import org.w3c.dom.*;
import org.xml.sax.InputSource;

/** Strict JPEG/HEIF/AVIF XMP range parser. A candidate still requires Android media validation. */
public final class MotionPhotoParser {
    private static final String CAMERA="http://ns.google.com/photos/1.0/camera/";
    private static final String CONTAINER="http://ns.google.com/photos/1.0/container/";
    private static final String ITEM="http://ns.google.com/photos/1.0/container/item/";
    private static final byte[] XMP="http://ns.adobe.com/xap/1.0/\0".getBytes(StandardCharsets.US_ASCII);
    public static final class Result {
        public String status="still", reason="", source="", videoMime="video/mp4";
        public long videoOffset, videoLength, imageLength, presentationTimestampUs=-1;
        // Some editors clear MotionPhoto but leave the movie in the container.
        public boolean disabledMotionTail;
        private List<long[]> xmpExtents = new ArrayList<>();
        Result state(String state,String message) { status=state;reason=message;return this; }
    }
    /** For album badges only. Read XMP headers, without copying an original or decoding its video. */
    public static boolean hasMotionBadge(File file) {
        try (Input in = new Input(file)) {
            String packet;
            if (in.read() == 255 && in.read() == 216) {
                JpegMetadata header = readJpeg(in, Math.min(file.length(), 2L * 1024 * 1024), true);
                if (header.multiplePackets || header.extended) return false;
                packet = header.packet;
            } else {
                packet = HeifContainer.read(file).xmp;
            }
            if (packet == null) return false;
            Document metadata = parseXml(packet);
            String motion = property(metadata, CAMERA, "MotionPhoto");
            return motion.isEmpty()
                    ? "1".equals(property(metadata, CAMERA, "MicroVideo"))
                    : "1".equals(motion);
        } catch (Exception unavailable) {
            return false;
        }
    }

    public static Result inspect(File file) {
        Result result=new Result();
        try (Input in=new Input(file)) {
            if(in.read()!=255 || in.read()!=216) {
                HeifContainer image=HeifContainer.read(file);
                result.source="isobmff-image";
                result.imageLength=image.imageEnd;result.xmpExtents=image.xmpExtents;
                if(image.xmp==null) return image.imageEnd<file.length()
                    ? result.state("unsupported","mpvd 缺少可验证的 XMP 目录") : result;
                return parseMetadata(file,result,parseXml(image.xmp),image.imageEnd,image.mime);
            }
            JpegMetadata primary = readJpeg(in,file.length());
            long imageEnd=in.position;
            result.xmpExtents=primary.xmpExtents;
            if(primary.extended) return result.state("unsupported","Extended XMP 暂未实现，不能确认资源完整性");
            if(primary.multiplePackets) return result.state("unsupported","多个 XMP 数据包尚未支持");
            Document metadata=primary.packet==null?null:parseXml(primary.packet);
            if (imageEnd < file.length()) {
                String modern = metadata == null ? "" : property(metadata,CAMERA,"MotionPhoto");
                boolean disabled = !modern.isEmpty() && !modern.equals("1");
                boolean unmarked = modern.isEmpty() && (metadata == null || property(metadata,CAMERA,"MicroVideo").isEmpty());
                if (disabled || unmarked) {
                    long gainMapEnd = auxiliaryGainMapEnd(in,file.length());
                    if (gainMapEnd == file.length()) return result;
                    if (disabled && gainMapEnd > imageEnd) imageEnd = gainMapEnd;
                }
            }
            if(metadata==null) return imageEnd<file.length()?result.state("unsupported","JPEG 含未解释的附加数据，不能当作普通照片完整导出"):result;
            return parseMetadata(file,result,metadata,imageEnd,"image/jpeg");
        } catch(UnsupportedOperationException e) {return result.state("unsupported",e.getMessage());}
        catch(Exception e) {return result.state("incomplete",e.getMessage()==null?"容器解析失败":e.getMessage());}
    }
    private static final class JpegMetadata {
        String packet;
        boolean multiplePackets;
        final List<long[]> xmpExtents=new ArrayList<>();
        boolean extended,scanned,hasFrame;
    }
    /** Starts immediately after SOI and stops at this image's structural EOI. */
    private static JpegMetadata readJpeg(Input in,long limit) throws IOException {
        return readJpeg(in, limit, false);
    }
    private static JpegMetadata readJpeg(Input in,long limit,boolean headersOnly) throws IOException {
        JpegMetadata image=new JpegMetadata();
        boolean entropy=false;
        while (in.position < limit) {
            int marker;
            if(entropy) {
                do {marker=in.read();} while(marker!=255);
                do {marker=in.read();} while(marker==255);
                if(marker==0 || marker>=0xd0 && marker<=0xd7) continue;
                entropy=false;
            } else {
                if(in.read()!=255) throw new IOException("JPEG marker 无效");
                do {marker=in.read();} while(marker==255);
            }
            if(marker==0xd9 || (headersOnly && marker==0xda)) return image;
            if(marker==0xd8 || marker==0 || marker==1 || marker>=0xd0 && marker<=0xd7)
                throw new IOException("JPEG marker 次序无效");
            int length=(in.read()<<8)+in.read();
            if(length<2 || length-2 > limit-in.position) throw new IOException("JPEG segment 截断");
            byte[] payload=in.bytes(length-2);
            if(marker==0xe1) {
                if(startsWith(payload,XMP)) {
                    if(image.packet!=null) image.multiplePackets=true;
                    else {
                        image.packet=new String(payload,XMP.length,payload.length-XMP.length,StandardCharsets.UTF_8).trim();
                        image.xmpExtents.add(new long[]{in.position-payload.length+XMP.length,payload.length-XMP.length});
                    }
                }
                else if(new String(payload,0,Math.min(40,payload.length),StandardCharsets.US_ASCII).startsWith("http://ns.adobe.com/xmp/extension/")) image.extended=true;
            }
            if(marker==0xda) { entropy=true; image.scanned=true; }
            if(marker>=0xc0 && marker<=0xcf && marker!=0xc4 && marker!=0xc8 && marker!=0xcc) image.hasFrame=true;
        }
        throw new IOException("JPEG 缺少结束标记");
    }
    private static long auxiliaryGainMapEnd(Input in,long end) {
        try {
            if(in.read()!=255 || in.read()!=216) return 0;
            JpegMetadata auxiliary=readJpeg(in,end);
            if(!auxiliary.hasFrame || !auxiliary.scanned || auxiliary.extended || (auxiliary.packet==null || auxiliary.multiplePackets)) return 0;
            Document metadata=parseXml(auxiliary.packet);
            String type=property(metadata,"http://ns.apple.com/pixeldatainfo/1.0/","AuxiliaryImageType");
            boolean valid = type.equals("urn:com:apple:photo:2020:aux:hdrgainmap")
                    || property(metadata,"http://ns.adobe.com/hdr-gain-map/1.0/","Version").equals("1.0");
            return valid ? in.position : 0;
        } catch(Exception unrecognizedTrailer) {
            return 0;
        }
    }
    private static Result parseMetadata(File file,Result result,Document document,long imageEnd,String primaryMime) throws Exception {
            String modern=property(document,CAMERA,"MotionPhoto");
            String legacy=property(document,CAMERA,"MicroVideo");
            if(!modern.isEmpty() && !modern.equals("1")) {
                if (imageEnd < file.length()) {
                    result.disabledMotionTail = true;
                    result.imageLength = imageEnd;
                    result.videoOffset = imageEnd;
                    result.videoLength = file.length() - imageEnd;
                }
                return result;
            }
            if(modern.equals("1")) {
                result.source="google-motion-photo-v1";
                NodeList directories=document.getElementsByTagNameNS(CONTAINER,"Directory");
                if(directories.getLength()!=1) throw new IOException("Motion Photo 缺少唯一的 Container Directory");
                String version=property(document,CAMERA,"MotionPhotoVersion");
                if(!version.isEmpty() && !version.equals("1")) return result.state("unsupported","不支持 MotionPhotoVersion="+version);
                Element directory=(Element)directories.item(0);
                NodeList items=directory.getElementsByTagNameNS(CONTAINER,"Item");
                if(!primaryMime.equals("image/jpeg")&&items.getLength()>2) return result.state("unsupported","HEIF/AVIF mpvd 仅支持单一视频 payload");
                if(items.getLength()<2) throw new IOException("目录中缺少图片或动态视频");
                long secondary=0,padding=0;
                int motionCount=0;
                for(int i=0;i<items.getLength();i++) {
                    Element item=(Element)items.item(i);
                    String semantic=itemProperty(item,"Semantic"),mime=itemProperty(item,"Mime");
                    if(mime.isEmpty() || semantic.isEmpty()) throw new IOException("目录项缺少 MIME 或 Semantic");
                    if(i==0) {
                        if(!semantic.equals("Primary") || !mime.equals(primaryMime)) throw new IOException("首目录项的主图片 MIME 不匹配");
                        String primaryLength=itemProperty(item,"Length");
                        if(!primaryLength.isEmpty() && positive(primaryLength)!=0) throw new IOException("主图片 Length 必须为 0");
                        String pad=itemProperty(item,"Padding"); padding=pad.isEmpty()?0:positive(pad);
                    } else {
                        if(semantic.equals("Primary")) throw new IOException("重复 Primary");
                        // 小米 JPEG 实况照片会在视频项显式写入零填充，不改变目录中的视频边界。
                        String itemPadding=itemProperty(item,"Padding");
                        boolean zeroVideoPadding=primaryMime.equals("image/jpeg") && semantic.equals("MotionPhoto") && itemPadding.equals("0");
                        if(!itemPadding.isEmpty() && !zeroVideoPadding) throw new IOException("非主项包含无效 Padding");
                        long length=positive(itemProperty(item,"Length"));
                        secondary=add(secondary,length);
                        if(semantic.equals("MotionPhoto")) {
                            motionCount++;
                            if(i!=items.getLength()-1 || length==0) throw new IOException("动态视频必须是最后一个非空目录项");
                            if(!mime.equals("video/mp4") && !mime.equals("video/quicktime")) return result.state("unsupported","尚不支持动态视频 MIME: "+mime);
                            result.videoLength=length;result.videoMime=mime;
                        }
                    }
                }
                if(!primaryMime.equals("image/jpeg") && padding!=8) throw new IOException("HEIF/AVIF mpvd Padding 必须为 8");
                if(motionCount!=1) throw new IOException("目录中动态视频不唯一或不存在");
                if(add(add(imageEnd,padding),secondary)!=file.length()) throw new IOException("目录长度、主图片结束位置和文件边界不一致");
                result.videoOffset=file.length()-result.videoLength;
                result.presentationTimestampUs=timestamp(property(document,CAMERA,"MotionPhotoPresentationTimestampUs"));
            } else if(legacy.equals("1")) {
                if(!primaryMime.equals("image/jpeg")) return result.state("unsupported","HEIF/AVIF 不支持 legacy MicroVideo 定位");
                result.source="google-microvideo-v1";
                String version=property(document,CAMERA,"MicroVideoVersion");
                if(!version.isEmpty() && !version.equals("1")) return result.state("unsupported","不支持 MicroVideoVersion="+version);
                result.videoLength=positive(property(document,CAMERA,"MicroVideoOffset"));
                result.videoOffset=file.length()-result.videoLength;
                result.presentationTimestampUs=timestamp(property(document,CAMERA,"MicroVideoPresentationTimestampUs"));
            } else return imageEnd<file.length() ? result.state("unsupported","未找到受支持的动态 XMP 标识，文件有附加数据") : result;
            if(result.videoLength<=0 || result.videoOffset<imageEnd || result.videoOffset>=file.length()) throw new IOException("视频偏移超出原始容器边界");
            validateMovieBoxes(file,result.videoOffset,result.videoLength);
            if(primaryMime.equals("image/jpeg"))result.imageLength=result.videoOffset;
            return result.state("candidate","容器边界已校验，仍需验证真实视频轨道与采样");
    }
    /** Copy image bytes without decoding/re-encoding, including any gainmap.
     * Equal-length XMP edits preserve HEIF extent offsets and disable stale motion flags. */
    public static void extractStill(File source,File output,Result parsed)throws IOException {
        if((!"candidate".equals(parsed.status) && !parsed.disabledMotionTail) || parsed.imageLength<=0 || parsed.imageLength>parsed.videoOffset)
            throw new IOException("没有已校验的独立图片范围");
        if(source.getCanonicalFile().equals(output.getCanonicalFile()))throw new IOException("不能覆盖原件");
        try {
            try(FileInputStream input=new FileInputStream(source);FileOutputStream target=new FileOutputStream(output)) {
                byte[] buffer=new byte[64*1024];long remaining=parsed.imageLength;
                while(remaining>0){int n=input.read(buffer,0,(int)Math.min(buffer.length,remaining));
                    if(n<0)throw new EOFException("图片范围截断");target.write(buffer,0,n);remaining-=n;}
            }
            ByteArrayOutputStream packet=new ByteArrayOutputStream();
            try(RandomAccessFile file=new RandomAccessFile(output,"rw")) {
                for(long[] range:parsed.xmpExtents){
                    if(range[0]<0||range[1]>2*1024*1024-packet.size()||range[0]+range[1]>file.length())throw new IOException("XMP 范围无效");
                    byte[] bytes=new byte[(int)range[1]];file.seek(range[0]);file.readFully(bytes);packet.write(bytes);
                }
                byte[] original=packet.toByteArray();String xml=new String(original,StandardCharsets.UTF_8);
                Document doc=parseXml(xml);
                Set<String> names=new HashSet<>();NodeList elements=doc.getElementsByTagName("*");
                for(int i=0;i<elements.getLength();i++){
                    Element element=(Element)elements.item(i);
                    if(CAMERA.equals(element.getNamespaceURI())&&Arrays.asList("MotionPhoto","MicroVideo").contains(element.getLocalName()))names.add(element.getNodeName());
                    for(String local:Arrays.asList("MotionPhoto","MicroVideo")){
                        Attr attr=element.getAttributeNodeNS(CAMERA,local);if(attr!=null)names.add(attr.getName());
                    }
                }
                for(String name:names){String q=java.util.regex.Pattern.quote(name);
                    xml=xml.replaceAll("("+q+"\\s*=\\s*['\"]\\s*)1(\\s*['\"])","$10$2");
                    xml=xml.replaceAll("(<"+q+"(?:\\s[^>]*)?>\\s*)1(\\s*</"+q+"\\s*>)","$10$2");
                }
                byte[] changed=xml.getBytes(StandardCharsets.UTF_8);
                if(changed.length!=original.length)throw new IOException("XMP 修改改变了数据长度");
                int offset=0;for(long[] range:parsed.xmpExtents){file.seek(range[0]);file.write(changed,offset,(int)range[1]);offset+=(int)range[1];}
            }
            if(!"still".equals(inspect(output).status))throw new IOException("独立图片仍包含动态声明");
        } catch(Exception error){output.delete();throw new IOException("提取独立图片失败",error);}
    }
    private static Document parseXml(String xml) throws Exception {
        if(xml.contains("<!DOCTYPE") || xml.contains("<!ENTITY")) throw new IOException("禁止 XML 外部实体或 DTD");
        DocumentBuilderFactory f=DocumentBuilderFactory.newInstance();
        f.setNamespaceAware(true);f.setExpandEntityReferences(false);
        return f.newDocumentBuilder().parse(new InputSource(new StringReader(xml)));
    }
    private static String property(Document d,String namespace,String local) throws IOException {
        String found="";
        NodeList all=d.getElementsByTagName("*");
        for(int i=0;i<all.getLength();i++) {
            Element e=(Element)all.item(i);
            if(e.hasAttributeNS(namespace,local)) found=unique(found,e.getAttributeNS(namespace,local).trim());
            if(namespace.equals(e.getNamespaceURI()) && local.equals(e.getLocalName())) found=unique(found,e.getTextContent().trim());
        }
        return found;
    }
    private static String unique(String old,String value) throws IOException {if(!old.isEmpty()&&!old.equals(value))throw new IOException("冲突的 XMP 属性");return value;}
    private static String itemProperty(Element e,String local) {
        if(e.hasAttributeNS(ITEM,local)) return e.getAttributeNS(ITEM,local).trim();
        NodeList children=e.getElementsByTagNameNS(ITEM,local);
        return children.getLength()==1?children.item(0).getTextContent().trim():"";
    }
    private static long positive(String value) throws IOException {try {long n=Long.parseLong(value);if(n<0)throw new NumberFormatException();return n;}catch(NumberFormatException e){throw new IOException("目录长度或偏移无效");}}
    private static long timestamp(String value) throws IOException {if(value.isEmpty())return -1;try{return Long.parseLong(value);}catch(NumberFormatException e){throw new IOException("时间戳无效");}}
    private static long add(long a,long b) throws IOException {if(a>Long.MAX_VALUE-b)throw new IOException("目录长度整数溢出");return a+b;}
    private static boolean startsWith(byte[] a,byte[] b) {if(a.length<b.length)return false;for(int i=0;i<b.length;i++)if(a[i]!=b[i])return false;return true;}
    private static void validateMovieBoxes(File file,long offset,long length) throws IOException {
        try(RandomAccessFile f=new RandomAccessFile(file,"r")) {
            long end=offset+length,position=offset;
            boolean ftyp=false,moov=false,mdat=false;
            while(position<end) {
                if(end-position<8)throw new IOException("视频 box header 截断");
                f.seek(position);long size=f.readInt() & 0xffffffffL;byte[] type=new byte[4];f.readFully(type);
                String name=new String(type,StandardCharsets.US_ASCII);long header=8;
                if(size==1) {if(end-position<16)throw new IOException("视频 extended box 截断");size=f.readLong();header=16;}
                else if(size==0)size=end-position;
                if(size<header || size>end-position)throw new IOException("视频 box 长度越界");
                if(position==offset && !name.equals("ftyp"))throw new IOException("视频不是可验证的 MP4/MOV ftyp 容器");
                if(name.equals("ftyp"))ftyp=size>=16;
                if(name.equals("moov"))moov=size>header;
                if(name.equals("mdat"))mdat=size>header;
                position+=size;
            }
            if(!ftyp || !moov || !mdat)throw new IOException("视频缺少 ftyp/moov/mdat 完整结构");
        }
    }
    private static final class Input implements Closeable {
        private final BufferedInputStream stream;long position;
        Input(File file)throws IOException {stream=new BufferedInputStream(new FileInputStream(file),65536);}
        int read()throws IOException {int b=stream.read();if(b<0)throw new EOFException("文件截断");position++;return b;}
        byte[] bytes(int n)throws IOException {byte[] b=new byte[n];int read=0;while(read<n){int k=stream.read(b,read,n-read);if(k<0)throw new EOFException("文件截断");read+=k;position+=k;}return b;}
        public void close()throws IOException {stream.close();}
    }
}
