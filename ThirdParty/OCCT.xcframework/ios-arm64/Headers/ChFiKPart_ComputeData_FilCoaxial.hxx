// This file is part of Open CASCADE Technology software library.
//
// This library is free software; you can redistribute it and/or modify it under
// the terms of the GNU Lesser General Public License version 2.1 as published
// by the Free Software Foundation, with special exception defined in the file
// OCCT_LGPL_EXCEPTION.txt. Consult the file LICENSE_LGPL_21.txt included in OCCT
// distribution for complete text of the license and disclaimer of any warranty.

#ifndef ChFiKPart_ComputeData_FilCoaxial_HeaderFile
#define ChFiKPart_ComputeData_FilCoaxial_HeaderFile

#include <Adaptor3d_Surface.hxx>
#include <ChFiDS_SurfData.hxx>
#include <TopAbs_Orientation.hxx>
#include <gp_Circ.hxx>

class TopOpeBRepDS_DataStructure;

//! Whether two surfaces, each a cylinder or a cone and not both
//! cylinders, share their axis, and the circle lies about that axis: the
//! constant-radius fillet of their edge is then a torus about the axis.
bool ChFiKPart_IsCoaxialPair(const Adaptor3d_Surface& S1,
                             const Adaptor3d_Surface& S2,
                             const gp_Circ&           Spine);

//! The torus of a constant-radius fillet between two coaxial surfaces of
//! revolution (a cylinder and a cone, or two cones) along a circle about
//! their axis.
bool ChFiKPart_MakeFilletCoaxial(TopOpeBRepDS_DataStructure&         DStr,
                                 const occ::handle<ChFiDS_SurfData>& Data,
                                 const Adaptor3d_Surface&            S1,
                                 const Adaptor3d_Surface&            S2,
                                 const TopAbs_Orientation            Or1,
                                 const TopAbs_Orientation            Or2,
                                 const double                        Radius,
                                 const gp_Circ&                      Spine,
                                 const double                        First,
                                 const TopAbs_Orientation            OrFace1);

//! Whether one surface is a sphere and the other a cylinder or a cone
//! whose axis passes through the sphere's centre, and the circle lies
//! about that axis.
bool ChFiKPart_IsCoaxialSpherePair(const Adaptor3d_Surface& S1,
                                   const Adaptor3d_Surface& S2,
                                   const gp_Circ&           Spine);

//! The fillet of a whole circle between a sphere and a cylinder or a cone
//! about one axis (ChFiKPart_IsCoaxialSpherePair) where the ball's centre
//! lies on the axis: the ball's sphere, its contact on the cylinder or the
//! cone the circle at its centre's height, its contact on the sphere the
//! point on the axis (the sphere's face closed to that point). False where
//! the ball's centre is off the axis.
bool ChFiKPart_MakeFilletCoaxialPole(TopOpeBRepDS_DataStructure&         DStr,
                                     const occ::handle<ChFiDS_SurfData>& Data,
                                     const Adaptor3d_Surface&            S1,
                                     const Adaptor3d_Surface&            S2,
                                     const TopAbs_Orientation            Or1,
                                     const TopAbs_Orientation            Or2,
                                     const double                        Radius,
                                     const gp_Circ&                      Spine,
                                     const double                        First,
                                     const TopAbs_Orientation            OrFace1);

#endif
