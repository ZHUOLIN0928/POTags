fn han(c:char)->bool{matches!(c,'\u{3400}'..='\u{9fff}'|'\u{20000}'..='\u{323af}')}

pub fn useful(text:&str,confidence:f32)->bool{
    let mut total=0;
    let mut valid=0;
    for c in text.chars().filter(|c|!c.is_whitespace()){
        total+=1;
        if han(c)||c.is_ascii_alphanumeric(){valid+=1;}
    }
    confidence>=0.55 && valid*2>=total && (valid>=2 || (valid==1 && total==1 && confidence>=0.9))
}

// Keep English tokens intact and allow matches inside continuous Chinese sentences.
pub fn tokenize(text:&str)->String{
    let mut result=String::new();
    for c in text.chars(){
        if han(c){result.push(' ');result.push(c);result.push(' ');}
        else{result.push(c);}
    }
    result
}

#[test]
fn noise(){
    assert!(!useful(".• 'i)",0.98));
    assert!(!useful("test",0.54));
    assert!(useful("环岛路 12",0.55));
    assert!(useful("福",0.95));
}
