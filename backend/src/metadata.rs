use flate2::read::ZlibDecoder;
use std::{fs::File,io::{self,Read,Seek,SeekFrom},path::Path};

const LIMIT: usize = 8 * 1024 * 1024;

pub fn generator(value: &str) -> Option<&'static str> {
    let value = value.to_ascii_lowercase();
    [
        ("openai","OpenAI"), ("dall-e","OpenAI"), ("dall·e","OpenAI"),
        ("gpt-image","OpenAI"), ("google ai","Google AI"), ("google imagen","Imagen"),
        ("google gemini","Gemini"), ("google deepmind","DeepMind"), ("豆包","豆包"),
        ("doubao","豆包"), ("seedream","Seedream"), ("可灵","可灵"),
        ("kling ai","Kling"), ("klingai","Kling"), ("comfyui","ComfyUI"),
        ("stable diffusion","Stable Diffusion"), ("midjourney","Midjourney"),
        ("flux.1","Flux"), ("flux dev","Flux"), ("trainedalgorithmicmedia","IPTC AI"),
        ("adobe firefly","Adobe Firefly"), ("class_type","ComfyUI"), ("negative prompt:","Stable Diffusion")
    ].into_iter().find(|(key,_)| value.contains(key)).map(|(_,label)|label)
}

#[cfg(target_os="macos")]
fn xmp(path:&Path) -> io::Result<String> {
    unsafe extern "C" {
        fn potags_xmp(path:*const std::ffi::c_char, buffer:*mut u8, capacity:usize)->usize;
    }
    let path = std::ffi::CString::new(path.as_os_str().as_encoded_bytes())?;
    let mut bytes=vec![0;65536];
    loop {
        // ImageIO copies only when the serialized packet fits the supplied buffer.
        let length=unsafe{potags_xmp(path.as_ptr(),bytes.as_mut_ptr(),bytes.len())};
        if length<=bytes.len(){return Ok(String::from_utf8_lossy(&bytes[..length]).into_owned())}
        if length>LIMIT{return Err(io::Error::other("XMP exceeds 8 MiB"))}
        bytes.resize(length,0);
    }
}

pub fn detect(path:&Path)->io::Result<Option<&'static str>> {
    #[cfg(target_os="macos")]
    if let Some(label)=generator(&xmp(path)?){return Ok(Some(label))}
    if path.extension().is_some_and(|ext|ext.eq_ignore_ascii_case("png")){
        return png_text(File::open(path)?)
    }
    Ok(None)
}

fn png_text(mut file:impl Read+Seek)->io::Result<Option<&'static str>> {
    let mut signature=[0;8];
    file.read_exact(&mut signature)?;
    if &signature!=b"\x89PNG\r\n\x1a\n"{return Ok(None)}
    loop {
        let mut header=[0;8];
        file.read_exact(&mut header)?;
        let length=u32::from_be_bytes(header[..4].try_into().unwrap()) as usize;
        let kind=&header[4..];
        if kind==b"IEND"{return Ok(None)}
        if matches!(kind,b"tEXt"|b"zTXt"|b"iTXt") && length<=LIMIT {
            let mut bytes=vec![0;length];
            file.read_exact(&mut bytes)?;
            if let Some(text)=decode_text(kind,&bytes) {
                if let Some(label)=generator(&text){return Ok(Some(label))}
            }
        }else{file.seek(SeekFrom::Current(length as i64))?;}
        file.seek(SeekFrom::Current(4))?;
    }
}

fn decode_text(kind:&[u8], bytes:&[u8])->Option<String>{
    let end=bytes.iter().position(|b|*b==0)?;
    let body=&bytes[end+1..];
    let (compressed,data)=match kind {
        b"zTXt"=>(true,body.strip_prefix(&[0])?),
        b"iTXt"=>{
            let [flag,0,rest @ ..]=body else{return None};
            (*flag==1,rest.splitn(3,|b|*b==0).nth(2)?)
        }
        _=>(false,body)
    };
    let mut decoded=Vec::new();
    let text=if compressed {
        ZlibDecoder::new(data).take(LIMIT as u64).read_to_end(&mut decoded).ok()?;
        &decoded[..]
    }else{data};
    Some(String::from_utf8_lossy(text).into_owned())
}

#[test]
fn compressed_metadata_after_pixels(){
    use std::io::{Cursor,Write};
    let mut encoder=flate2::write::ZlibEncoder::new(Vec::new(),Default::default());
    encoder.write_all("豆包".as_bytes()).unwrap();
    let compressed=encoder.finish().unwrap();
    for (kind,prefix) in [(b"zTXt",&b"Software\0\0"[..]),(b"iTXt",&b"Software\0\x01\0zh\0\0"[..])]{
        let mut png=b"\x89PNG\r\n\x1a\n".to_vec();
        for (tag,data) in [(b"IDAT",vec![0;150000]),(kind,[prefix,&compressed].concat())]{
            png.extend((data.len() as u32).to_be_bytes());
            png.extend(tag);
            png.extend(data);
            png.extend([0;4]);
        }
        assert_eq!(png_text(Cursor::new(png)).unwrap(),Some("豆包"));
    }
}
