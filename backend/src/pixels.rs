use anyhow::{ensure,Result};
use image::RgbImage;
use std::{ffi::{c_char,CString},path::Path,ptr};

unsafe extern "C" {
    fn potags_image_dimensions(path:*const c_char, size:*mut u32)->bool;
    fn potags_preview(path:*const c_char, buffer:*mut u8, edge:usize, size:*mut u32)->bool;
    fn potags_crop(path:*const c_char, buffer:*mut u8, size:*mut u32, rect:*const u32)->bool;
}

pub fn header_dimensions(path:&Path)->Result<(u32,u32)> {
    let path=CString::new(path.as_os_str().as_encoded_bytes())?;
    let mut size=[0u32;2];
    ensure!(unsafe{potags_image_dimensions(path.as_ptr(),size.as_mut_ptr())},"无法读取图片头尺寸");
    Ok((size[0],size[1]))
}

pub fn original_dimensions(path:&Path)->Result<(u32,u32)> {
    let path=CString::new(path.as_os_str().as_encoded_bytes())?;
    let mut size=[0;2];
    // A null rect requests dimensions only.
    ensure!(unsafe{potags_crop(path.as_ptr(),ptr::null_mut(),size.as_mut_ptr(),ptr::null())},"无法读取原图尺寸");
    Ok((size[0],size[1]))
}

pub fn preview(path:&Path)->Result<RgbImage>{render(path,None)}

pub fn read_rgb_crop(path:&Path,x:u32,y:u32,w:u32,h:u32)->Result<RgbImage>{
    render(path,Some([x,y,w,h]))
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
