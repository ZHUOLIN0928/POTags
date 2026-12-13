use anyhow::{ensure,Result};
use image::RgbImage;
use std::{ffi::{c_char,CString},path::Path,ptr};

unsafe extern "C" {
    fn potags_image_dimensions(path:*const c_char, size:*mut u32)->bool;
    fn potags_preview(path:*const c_char, buffer:*mut u8, edge:usize, size:*mut u32)->bool;
    fn potags_crop(path:*const c_char, buffer:*mut u8, size:*mut u32, rect:*const u32)->bool;
    fn potags_crop_multi(path:*const c_char, size:*mut u32, count:usize, rects:*const u32, buffers:*const *mut u8)->bool;
}

pub fn header_dimensions(path:&Path)->Result<(u32,u32)> {
    let path=CString::new(path.as_os_str().as_encoded_bytes())?;
    let mut size=[0u32;2];
    ensure!(unsafe{potags_image_dimensions(path.as_ptr(),size.as_mut_ptr())},"无法读取图片头尺寸");
    Ok((size[0],size[1]))
}

pub fn original_dimensions(path:&Path)->Result<(u32,u32)> {
    if let Ok(dims) = header_dimensions(path) {
        return Ok(dims);
    }
    let path=CString::new(path.as_os_str().as_encoded_bytes())?;
    let mut size=[0;2];
    // A null rect requests dimensions only.
    ensure!(unsafe{potags_crop(path.as_ptr(),ptr::null_mut(),size.as_mut_ptr(),ptr::null())},"无法读取原图尺寸");
    Ok((size[0],size[1]))
}

pub fn preview(path:&Path)->Result<RgbImage>{preview_edge(path,640)}

pub fn preview_edge(path:&Path,edge:u32)->Result<RgbImage>{
    let edge = edge.clamp(64, 2048);
    let path=CString::new(path.as_os_str().as_encoded_bytes())?;
    let mut size=[0;2];
    let count=edge as usize*edge as usize;
    let mut data=vec![0u8;count*4];
    let ok=unsafe{potags_preview(path.as_ptr(),data.as_mut_ptr(),edge as usize,size.as_mut_ptr())};
    ensure!(ok,"ImageIO 解码失败");
    let mut rgb=RgbImage::new(size[0],size[1]);
    for (pixel,src) in rgb.pixels_mut().zip(data.chunks_exact(4)){pixel.0.copy_from_slice(&src[..3]);}
    Ok(rgb)
}

pub fn read_rgb_crop(path:&Path,x:u32,y:u32,w:u32,h:u32)->Result<RgbImage>{
    render(path,Some([x,y,w,h]))
}

/// 单次解码原图并批量裁出多个人脸区域，避免合照 N 张人脸重复全分辨率解码。
pub fn read_rgb_crops(path:&Path, rects:&[[u32;4]])->Result<Vec<RgbImage>>{
    if rects.is_empty() { return Ok(Vec::new()); }
    if rects.len() == 1 {
        let [x,y,w,h] = rects[0];
        return Ok(vec![read_rgb_crop(path, x, y, w, h)?]);
    }
    let cpath=CString::new(path.as_os_str().as_encoded_bytes())?;
    let mut size=[0u32;2];
    let mut flat_rects=Vec::with_capacity(rects.len()*4);
    let mut bufs:Vec<Vec<u8>>=Vec::with_capacity(rects.len());
    for &[x,y,w,h] in rects {
        let count=w as usize * h as usize;
        ensure!(count > 0 && count <= 64_000_000, "裁剪区域非法或过大");
        flat_rects.extend_from_slice(&[x,y,w,h]);
        bufs.push(vec![0u8; count * 4]);
    }
    let mut ptrs:Vec<*mut u8>=bufs.iter_mut().map(|b| b.as_mut_ptr()).collect();
    let ok=unsafe{
        potags_crop_multi(cpath.as_ptr(), size.as_mut_ptr(), rects.len(), flat_rects.as_ptr(), ptrs.as_mut_ptr())
    };
    ensure!(ok, "ImageIO 批量裁剪失败");
    let mut out=Vec::with_capacity(rects.len());
    for (buf, &[_,_,w,h]) in bufs.into_iter().zip(rects.iter()) {
        let mut rgb=RgbImage::new(w,h);
        for (pixel,src) in rgb.pixels_mut().zip(buf.chunks_exact(4)) {
            pixel.0.copy_from_slice(&src[..3]);
        }
        out.push(rgb);
    }
    Ok(out)
}

fn render(path:&Path,rect:Option<[u32;4]>)->Result<RgbImage>{
    let path=CString::new(path.as_os_str().as_encoded_bytes())?;
    let mut size=[0;2];
    let [_,_,w,h]=rect.unwrap_or([0,0,640,640]);
    let count=w as usize*h as usize;
    ensure!(count<=64_000_000,"裁剪区域过大");
    let mut data=vec![0u8;count*4];
    // Both functions draw synchronously into a caller-owned RGBX buffer.
    let ok=unsafe{match rect{
        Some(coords)=>potags_crop(path.as_ptr(),data.as_mut_ptr(),size.as_mut_ptr(),coords.as_ptr()),
        None=>potags_preview(path.as_ptr(),data.as_mut_ptr(),640,size.as_mut_ptr()),
    }};
    ensure!(ok,"ImageIO 解码失败");
    let (width,height)=if rect.is_some(){(w,h)}else{(size[0],size[1])};
    let mut rgb=RgbImage::new(width,height);
    for (pixel,src) in rgb.pixels_mut().zip(data.chunks_exact(4)){pixel.0.copy_from_slice(&src[..3]);}
    Ok(rgb)
}
