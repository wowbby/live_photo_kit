package dev.livephoto.kit;

import java.io.*;
import java.nio.charset.StandardCharsets;
import java.util.*;

/** Bounded ISO-BMFF image/XMP reader. Unknown layouts are never guessed from byte patterns. */
final class HeifContainer {
    String mime, xmp;
    long imageEnd;
    List<long[]> xmpExtents = new ArrayList<>();
    private static final int MAX_METADATA=2*1024*1024, MAX_ITEMS=4096;
    private static final class Box {
        final long start,data,end; final String type; final boolean zero;
        Box(long start,long data,long end,String type,boolean zero){this.start=start;this.data=data;this.end=end;this.type=type;this.zero=zero;}
    }
    private static final class Item {final long id;final boolean xmp;Item(long id,boolean xmp){this.id=id;this.xmp=xmp;}}
    static HeifContainer read(File file)throws IOException {
        try(RandomAccessFile f=new RandomAccessFile(file,"r")){
            if(f.length()<16)throw new UnsupportedOperationException("不是受支持的 JPEG/HEIF/AVIF 图片");
            f.seek(4);if(!type(f).equals("ftyp"))throw new UnsupportedOperationException("未知图片容器");
            List<Box> top=boxes(f,0,f.length());
            Box ftyp=unique(top,"ftyp",true),meta=unique(top,"meta",false),mpvd=unique(top,"mpvd",false);
            HeifContainer image=new HeifContainer();image.mime=imageMime(f,ftyp);
            if(meta==null)throw new UnsupportedOperationException("HEIF/AVIF 缺少可验证的 meta 结构");
            for(Box b:top)if(!Arrays.asList("ftyp","meta","mdat","free","skip","mpvd").contains(b.type))
                throw new UnsupportedOperationException("尚不支持 HEIF/AVIF 顶层 box: "+b.type);
            image.imageEnd=mpvd==null?f.length():mpvd.start;
            if(mpvd!=null&&(mpvd.zero||mpvd.data-mpvd.start!=8||mpvd.end!=f.length()))
                throw new IOException("mpvd 必须使用显式 8 字节 header 且为最后一个 box");
            if(mpvd!=null&&mpvd.end==mpvd.data)throw new IOException("mpvd 视频为空");
            f.seek(meta.data);if(fullVersion(f,meta.end)!=0)throw new UnsupportedOperationException("未知 meta 版本");
            List<Box> children=boxes(f,meta.data+4,meta.end);
            Box iinf=unique(children,"iinf",true),iloc=unique(children,"iloc",true),pitm=unique(children,"pitm",true),idat=unique(children,"idat",false);
            Map<Long,Item> items=items(f,iinf);
            f.seek(pitm.data);int pv=fullVersion(f,pitm.end);
            if(pv>1)throw new UnsupportedOperationException("未知 pitm 版本");
            long primary=uint(f,pv==0?2:4,pitm.end);
            if(!items.containsKey(primary)||items.get(primary).xmp)throw new IOException("主图片 item 不存在");
            Map<Long,List<long[]>> locations=locations(f,iloc,idat,top,image.imageEnd);
            if(!locations.containsKey(primary))throw new IOException("主图片缺少 iloc");
            for(Item item:items.values())if(item.xmp){
                if(image.xmp!=null)throw new UnsupportedOperationException("多个 HEIF XMP item 尚未支持");
                List<long[]> extents=locations.get(item.id);
                if(extents==null||extents.isEmpty())throw new IOException("XMP 缺少 iloc extent");
                image.xmpExtents = extents;
                ByteArrayOutputStream xml=new ByteArrayOutputStream();
                for(long[] extent:extents){
                    if(extent[1]>MAX_METADATA-xml.size())throw new UnsupportedOperationException("XMP 超过 2 MiB 解析上限");
                    byte[] bytes=new byte[(int)extent[1]];f.seek(extent[0]);f.readFully(bytes);xml.write(bytes);
                }
                image.xmp=new String(xml.toByteArray(),StandardCharsets.UTF_8).trim();
            }
            return image;
        }
    }
    private static String imageMime(RandomAccessFile f,Box box)throws IOException {
        if(box.end-box.data>4096)throw new UnsupportedOperationException("ftyp 品牌表超过解析上限");
        if(box.end-box.data<8||(box.end-box.data)%4!=0)throw new IOException("ftyp 长度无效");
        Set<String> brands=new HashSet<>();f.seek(box.data);brands.add(type(f));f.skipBytes(4);
        while(f.getFilePointer()<box.end)brands.add(type(f));
        if(brands.contains("avis")||brands.contains("msf1"))throw new UnsupportedOperationException("HEIF/AVIF 图像序列尚未支持");
        if(brands.contains("avif"))return "image/avif";
        if(brands.contains("heic")||brands.contains("heix"))return "image/heic";
        throw new UnsupportedOperationException("未识别的 HEIF/AVIF 品牌");
    }
    private static Map<Long,Item> items(RandomAccessFile f,Box iinf)throws IOException {
        f.seek(iinf.data);int version=fullVersion(f,iinf.end);
        if(version>1)throw new UnsupportedOperationException("未知 iinf 版本");
        long count=uint(f,version==0?2:4,iinf.end);
        if(count>MAX_ITEMS)throw new UnsupportedOperationException("item 数量超过解析上限");
        List<Box> entries=boxes(f,f.getFilePointer(),iinf.end);
        if(entries.size()!=count)throw new IOException("iinf item 数量不一致");
        Map<Long,Item> result=new HashMap<>();
        for(Box box:entries){
            if(!box.type.equals("infe"))throw new UnsupportedOperationException("未知 item info box");
            f.seek(box.data);int v=fullVersion(f,box.end);
            if(v!=2&&v!=3)throw new UnsupportedOperationException("仅支持 infe v2/v3");
            long id=uint(f,v==2?2:4,box.end);
            if(uint(f,2,box.end)!=0)throw new UnsupportedOperationException("加密的 HEIF item 尚未支持");
            if(box.end-f.getFilePointer()<4)throw new IOException("infe type 截断");
            String type=type(f);cstring(f,box.end);
            boolean xmp=false;
            if(type.equals("mime")){
                xmp=cstring(f,box.end).equals("application/rdf+xml");
                if(f.getFilePointer()<box.end&&!cstring(f,box.end).isEmpty())throw new UnsupportedOperationException("编码的 MIME item 尚未支持");
            }
            if(result.put(id,new Item(id,xmp))!=null)throw new IOException("重复的 item ID");
        }
        return result;
    }
    private static Map<Long,List<long[]>> locations(RandomAccessFile f,Box iloc,Box idat,List<Box> top,long imageEnd)throws IOException {
        f.seek(iloc.data);int version=fullVersion(f,iloc.end);
        if(version>2)throw new UnsupportedOperationException("未知 iloc 版本");
        int sizes=(int)uint(f,1,iloc.end),extra=(int)uint(f,1,iloc.end);
        int offsetSize=sizes>>4,lengthSize=sizes&15,baseSize=extra>>4,indexSize=version==0?0:extra&15;
        for(int n:new int[]{offsetSize,lengthSize,baseSize,indexSize})if(n!=0&&n!=4&&n!=8)throw new UnsupportedOperationException("未知 iloc 字段宽度");
        long count=uint(f,version==2?4:2,iloc.end);
        if(count>MAX_ITEMS)throw new UnsupportedOperationException("iloc item 数量超过解析上限");
        Map<Long,List<long[]>> result=new HashMap<>();
        long totalExtents=0;
        for(int i=0;i<count;i++){
            long id=uint(f,version==2?4:2,iloc.end);
            long method=version==0?0:uint(f,2,iloc.end);
            if(method>1)throw new UnsupportedOperationException("仅支持文件偏移或 idat 构造方式");
            if(uint(f,2,iloc.end)!=0)throw new UnsupportedOperationException("外部 item 数据引用尚未支持");
            long base=uint(f,baseSize,iloc.end),extentCount=uint(f,2,iloc.end);
            if(extentCount==0||extentCount>MAX_ITEMS)throw new IOException("iloc extent 数量无效");
            totalExtents+=extentCount;
            if(totalExtents>MAX_ITEMS)throw new UnsupportedOperationException("extent 总数超过解析上限");
            List<long[]> extents=new ArrayList<>();
            for(int j=0;j<extentCount;j++){
                uint(f,indexSize,iloc.end);
                long offset=uint(f,offsetSize,iloc.end),length=uint(f,lengthSize,iloc.end);
                if(length==0)throw new UnsupportedOperationException("隐式长度 extent 尚未支持");
                long start=add(base,offset);
                if(method==1){if(idat==null)throw new IOException("iloc 引用缺失的 idat");start=add(idat.data,start);}
                long end=add(start,length);
                boolean valid=false;
                if(method==1)valid=start>=idat.data&&end<=idat.end;
                else for(Box box:top)if(box.type.equals("mdat")&&start>=box.data&&end<=box.end)valid=true;
                if(!valid||end>imageEnd)throw new IOException("iloc extent 不在主图片数据范围内");
                extents.add(new long[]{start,length});
            }
            if(result.put(id,extents)!=null)throw new IOException("重复 iloc item ID");
        }
        if(f.getFilePointer()!=iloc.end)throw new IOException("iloc 长度不一致");
        return result;
    }
    private static List<Box> boxes(RandomAccessFile f,long start,long end)throws IOException {
        List<Box> boxes=new ArrayList<>();
        while(start<end){
            if(boxes.size()>=MAX_ITEMS)throw new UnsupportedOperationException("box 数量超过解析上限");
            if(end-start<8)throw new IOException("ISOBMFF box header 截断");
            f.seek(start);long size=uint(f,4,end);String type=type(f);long header=8;boolean zero=size==0;
            if(size==1){size=uint(f,8,end);header=16;}else if(size==0)size=end-start;
            if(size<header||size>end-start)throw new IOException("ISOBMFF box 长度越界");
            boxes.add(new Box(start,start+header,start+size,type,zero));start+=size;
        }return boxes;
    }
    private static Box unique(List<Box> boxes,String type,boolean required)throws IOException {
        Box found=null;for(Box box:boxes)if(box.type.equals(type)){if(found!=null)throw new IOException("重复 "+type+" box");found=box;}
        if(found==null&&required)throw new IOException("缺少 "+type+" box");return found;
    }
    private static int fullVersion(RandomAccessFile f,long end)throws IOException {return (int)(uint(f,4,end)>>>24);}
    private static long uint(RandomAccessFile f,int size,long end)throws IOException {
        if(size>8||end-f.getFilePointer()<size)throw new IOException("ISOBMFF 字段截断");
        long result=0;for(int i=0;i<size;i++){int b=f.readUnsignedByte();if(i==0&&size==8&&b>=128)throw new IOException("64 位偏移溢出");result=(result<<8)|b;}return result;
    }
    private static long add(long a,long b)throws IOException {if(a>Long.MAX_VALUE-b)throw new IOException("ISOBMFF 偏移溢出");return a+b;}
    private static String type(RandomAccessFile f)throws IOException {byte[] bytes=new byte[4];f.readFully(bytes);return new String(bytes,StandardCharsets.US_ASCII);}
    private static String cstring(RandomAccessFile f,long end)throws IOException {
        ByteArrayOutputStream bytes=new ByteArrayOutputStream();
        while(f.getFilePointer()<end){int b=f.readUnsignedByte();if(b==0)return new String(bytes.toByteArray(),StandardCharsets.UTF_8);if(bytes.size()>=4096)throw new UnsupportedOperationException("item 字符串超过上限");bytes.write(b);}
        throw new IOException("infe 字符串未终止");
    }
}
